defmodule BrandoAdmin.Components.Form.OldPages do
  @moduledoc """
  The one thing a page from before the edit session stored its editors' work is
  still heard for: what was typed in it that its server hadn't stored when the
  upgrade came. Those are pages of 0.55's development versions, which wrote whole
  copies. It is kept as one, as they did, and offered to its editor.

  Its script holds nothing of what is typed but the inputs themselves. When it is
  back, LiveView sends its forms as they were, the entry's as `recover_form` and
  one for each block as `ignore`, the name the new markup has for that. It then
  puts what is saved in the inputs, and the script sends them (`draft_capture`)
  if something in them wasn't stored. So the copy is of what came before
  (`recovered/2`). What is typed from then on reaches the session as any typing.

  `recover_blocks` is ignored.

  A page of 0.54.0 asks for nothing. LiveView sends its entry's form as
  `recover_form` too, but its script has no `draft_capture`, and its blocks' forms
  have no `id`, without which LiveView doesn't send them. What was typed in it and
  not saved goes with the upgrade.

  TODO: remove in 0.56, with `Brando.Drafts.write/6`.
  """

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [push_event: 3]

  alias Brando.Drafts
  alias Brando.Drafts.Modules
  alias Brando.Drafts.Params
  alias BrandoAdmin.Components.Form.Drafts, as: FormDrafts
  alias BrandoAdmin.Components.Form.LockedFields

  require Logger

  @doc "The entry's form as a page that is back had it. One opened since the upgrade names its draft in it."
  def recovered(socket, %{"__entry_draft" => _token}), do: socket
  def recovered(socket, params), do: assign(socket, :old_page, Map.put(old_page(socket), :main, params))

  @doc "The same for the form of the block `uid`, which only such a page sends."
  def recovered_block(socket, uid, params),
    do: assign(socket, :old_page, Map.update!(old_page(socket), :blocks, &Map.put(&1, uid, block_params(params))))

  defp old_page(%{assigns: assigns}), do: assigns[:old_page] || %{main: nil, blocks: %{}}

  @doc "The script's word that the page has something that wasn't stored, with its inputs as they are now."
  def keep_capture(%{assigns: %{old_page: :kept}} = socket, params), do: stored(socket, params, page_copy())

  def keep_capture(%{assigns: %{draft: %{}, blocks_ready?: true}} = socket, params) do
    before = old_page(socket)
    main = before.main || Plug.Conn.Query.decode(params["main"] || "")

    now =
      Map.new(params["blocks"] || %{}, fn {uid, form} -> {uid, form |> Plug.Conn.Query.decode() |> block_params()} end)

    payload = payload(socket, main, Map.merge(now, before.blocks))

    if payload == payload(socket, %{}, %{}),
      do: stored(socket, params, page_copy()),
      else: write(socket, params, payload, page_copy())
  rescue
    error ->
      Logger.error("A form from before the upgrade could not be kept: #{inspect(error.__struct__)}")
      socket
  end

  def keep_capture(socket, _params), do: socket

  # One page keeps to one copy
  defp page_copy do
    with nil <- Process.get(__MODULE__) do
      id = Ecto.UUID.generate()
      Process.put(__MODULE__, id)
      id
    end
  end

  defp write(%{assigns: %{schema: schema, entry: entry}} = socket, params, payload, id) do
    identity = FormDrafts.identity(socket)
    version = Brando.Blueprint.Snapshot.get_current_version(schema)
    generation = System.unique_integer([:positive, :monotonic])

    case Drafts.write(identity, id, generation, payload, Drafts.fingerprint(entry), version) do
      {:ok, _} -> socket |> stored(params, id) |> FormDrafts.refresh()
      _ -> socket
    end
  end

  # Its script waits for this before it lets go of the text
  defp stored(socket, params, id) do
    socket = if socket.assigns[:old_page], do: assign(socket, :old_page, :kept), else: socket

    push_event(socket, "b:draft-saved", %{
      id: socket.assigns.id,
      generation: params["generation"],
      request_id: params["request_id"],
      draft_id: id
    })
  end

  defp payload(%{assigns: assigns}, main, forms) do
    %{schema: schema, form_blueprint: blueprint, entry: entry, current_user: user, singular: singular} = assigns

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

    blocks =
      Map.new(saved["blocks"], fn {field, rows} ->
        {field, Enum.map(rows, &Map.update!(&1, "block", fn block -> Params.overlay_block(block, forms) end))}
      end)

    main = FormDrafts.main_params(schema, blueprint, changeset)
    %{saved | "main" => main, "blocks" => blocks} |> Map.put("modules", Modules.manifest(blocks))
  end

  defp block_params(params), do: params["entry_block"] || params["child_block"] || %{}
end
