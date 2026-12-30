defmodule BrandoAdmin.Components.Form.Input.Image do
  @moduledoc false
  use BrandoAdmin, :live_component
  use Gettext, backend: Brando.Gettext

  import Ecto.Changeset

  alias Brando.Images.Focal
  alias BrandoAdmin.Components.Assets.MediaField
  alias BrandoAdmin.Components.Content
  alias BrandoAdmin.Components.Form.Input
  alias BrandoAdmin.Components.Form.Input.FormId
  alias BrandoAdmin.Components.Form.Input.SubformHelpers
  alias BrandoAdmin.Components.Form.Primitives
  alias BrandoAdmin.LiveView.Form.ProcessingWatch

  # prop field, :atom
  # prop label, :string
  # prop placeholder, :string
  # prop instructions, :string
  # prop opts, :list, default: []
  # prop current_user, :map
  # prop uploads, :map
  # prop on_change, :fun

  # data class, :string
  # data monospace, :boolean
  # data disabled, :boolean
  # data debounce, :integer
  # data compact, :boolean

  # data show_edit_meta, :boolean, default: false
  # data focal, :any
  # data image, :any
  # data file_name, :any
  # data relation_field, :atom

  def mount(socket) do
    {:ok,
     socket
     |> assign_new(:focal, fn -> {nil, nil} end)
     |> assign_new(:opts, fn -> [] end)
     |> assign_new(:previous_image_id, fn -> nil end)
     |> assign_new(:label, fn -> nil end)
     |> assign_new(:instructions, fn -> nil end)
     |> assign_new(:path, fn -> [] end)
     |> assign_new(:image, fn -> nil end)
     |> assign_new(:image_id, fn -> nil end)
     |> assign_new(:parent_form, fn -> nil end)
     # Optional: only a block's image field hands one down, so the callers that
     # do not — an entry's own image fields, the meta drawer — reached
     # `select_image` with no such key at all and took the LiveView down with a
     # KeyError on picking an image.
     |> assign_new(:on_change, fn -> nil end)
     |> assign_new(:small, fn -> false end)
     |> assign_new(:square, fn -> false end)
     |> assign_new(:placeholder, fn -> nil end)}
  end

  # Processing finished for the image this field shows, reported to every
  # editor with the entry open (`ProcessingWatch`). The form refreshes the
  # image in its changeset and entry, which re-renders the field; showing it
  # here as well keeps the field from waiting on that render.
  def update(%{event: "image_processed", image: image}, socket) do
    %{image: current, field: field, form_id: form_id} = socket.assigns

    if current && current.id == image.id do
      send_update(BrandoAdmin.Components.Form,
        id: form_id,
        event: "entry_field_asset_processed",
        field: field.field,
        path: Brando.Utils.get_path_from_field_name(field.form.name),
        asset: image
      )

      {:ok,
       socket
       |> assign(:image, image)
       |> assign(:focal, focal_xy(image))
       |> assign(:file_name, image.path && Path.basename(image.path))
       |> ProcessingWatch.watch(__MODULE__, :image, [image])}
    else
      {:ok, socket}
    end
  end

  def update(assigns, socket) do
    socket =
      socket
      |> assign(assigns)
      # A subform row's field is handed `form_id: nil` and the subform's
      # `parent_form_id`.
      |> then(
        &assign(&1, :form_id, &1.assigns[:form_id] || &1.assigns[:parent_form_id] || FormId.for_form(assigns.field.form))
      )

    changeset = assigns.field.form.source
    relation_field_atom = String.to_existing_atom("#{assigns.field.field}_id")
    relation_field = assigns.field.form[relation_field_atom]
    image_id = changeset |> get_field(relation_field_atom) |> try_force_int()
    image_from_changeset = SubformHelpers.held_record(changeset, assigns.field.field)
    full_path_fk = socket.assigns.path ++ [relation_field_atom]

    {socket, image} = resolve_image(socket, image_id, image_from_changeset, full_path_fk)

    file_name = if is_map(image) && image.path, do: Path.basename(image.path)

    {:ok,
     socket
     |> prepare_input_component()
     |> assign(:file_name, file_name)
     |> assign_new(:editable, fn -> Keyword.get(socket.assigns.opts, :editable, true) end)
     # Assigned on every update: a subform row's position, and so the name of
     # its id input, changes when a row above it is removed (#3157)
     |> assign(:relation_field, relation_field)
     |> ProcessingWatch.watch(__MODULE__, :image, [image])}
  end

  # Resolves which image to display by comparing the changeset FK, the cached
  # image in assigns, and the image association from the changeset. Returns
  # {updated_socket, image_or_nil}.
  defp resolve_image(socket, image_id, image_from_changeset, full_path_fk) do
    %{image: image, focal: focal} = socket.assigns

    cond do
      # Nested form edge case: image struct has no ID and FK is nil.
      # Try resolving via the nested changeset path.
      unsaved_image_without_fk?(image, image_id) ->
        fetch_image_by_path(socket, full_path_fk)

      # FK cleared — discard the currently loaded image
      is_nil(image_id) and not is_nil(image) ->
        {socket |> assign(:focal, {nil, nil}) |> assign(:image_id, nil) |> assign(:image, nil), nil}

      # Image not loaded yet, or FK now points to a different image — fetch from DB
      image_id_needs_fetch?(image, image_id) ->
        fetch_image(socket, image_id)

      # Cached image's focal diverged from tracked focal — refetch latest from DB
      focal_diverged?(image, focal) ->
        fetch_image(socket, image_id)

      true ->
        refresh_cached_image(socket, image_id, image_from_changeset)
    end
  end

  defp refresh_cached_image(socket, image_id, image_from_changeset) do
    %{image: image, image_id: prev_image_id, focal: focal} = socket.assigns

    cond do
      # Changeset carries a fresher version of the image's display attributes
      not is_nil(image) and not is_nil(image_from_changeset) and
          image_display_changed?(image, image_from_changeset, focal) ->
        {socket
         |> assign(:image, image_from_changeset)
         |> assign(:focal, focal_xy(image_from_changeset)), image_from_changeset}

      # FK value updated but no fetch needed (image already matches)
      image_id != prev_image_id ->
        {assign(socket, :image_id, image_id), image}

      # Image still processing. A form LiveView reports when it is done
      # (`ProcessingWatch`); anywhere else, poll the database on each update.
      not is_nil(image) and image.status == :unprocessed and not ProcessingWatch.enabled?() ->
        fetch_image(socket, image_id)

      true ->
        {socket, image}
    end
  end

  defp unsaved_image_without_fk?(image, image_id),
    do: not is_nil(image) and is_nil(image.id) and is_nil(image_id)

  defp focal_diverged?(image, focal),
    do: not is_nil(image) and focal != {nil, nil} and focal != focal_xy(image)

  defp focal_xy(image) do
    %{x: x, y: y} = Focal.of(image)
    {x, y}
  end

  defp image_id_needs_fetch?(nil, image_id), do: not is_nil(image_id)

  defp image_id_needs_fetch?(image, image_id),
    do: not is_nil(image_id) and to_string(image.id) != to_string(image_id)

  defp image_display_changed?(image, from_changeset, focal) do
    (focal != {nil, nil} and focal_xy(from_changeset) != focal) or
      image.title != from_changeset.title or
      image.credits != from_changeset.credits or
      image.alt != from_changeset.alt or
      (image.id == from_changeset.id and
         (image.width != from_changeset.width or
            image.height != from_changeset.height or
            fresher_status?(from_changeset, image)))
  end

  # Which copy of the same image is newer, when their statuses differ: an
  # older one was read before the other's processing finished or restarted
  # (a subform's image after `ProcessingWatch` reported it processed, or a
  # crop that resets the image to unprocessed). `updated_at` has whole
  # seconds, so on a tie the processed copy wins: processing finishing in the
  # same second as the upload is likelier than a reset in the same second as
  # processing finishing.
  defp fresher_status?(%{status: status}, %{status: status}), do: false

  defp fresher_status?(from_changeset, image) do
    case compare_updated(from_changeset, image) do
      :gt -> true
      :lt -> false
      :eq -> from_changeset.status == :processed
    end
  end

  defp compare_updated(%{updated_at: %module{} = a}, %{updated_at: %module{} = b})
       when module in [NaiveDateTime, DateTime],
       do: module.compare(a, b)

  defp compare_updated(_from_changeset, _image), do: :eq

  defp fetch_image(socket, image_id) do
    case Brando.Images.get_image(image_id) do
      {:ok, image} ->
        {socket
         |> assign(:image, image)
         |> assign(:image_id, image_id)
         |> assign(:focal, focal_xy(image)), image}

      {:error, _} ->
        {socket, nil}
    end
  end

  defp fetch_image_by_path(socket, full_path_fk) do
    changeset = socket.assigns.field.form.source

    image_id =
      changeset
      |> EctoNestedChangeset.get_at(full_path_fk)
      |> try_force_int()

    case Brando.Images.get_image(image_id) do
      {:ok, image} ->
        {socket |> assign(:image, image) |> assign(:image_id, image_id), image}

      {:error, _} ->
        {socket, nil}
    end
  end

  def try_force_int(str) when is_binary(str), do: String.to_integer(str)
  def try_force_int(int) when is_integer(int), do: int
  def try_force_int(val), do: val

  def render(assigns) do
    ~H"""
    <div>
      <Primitives.field_base
        :if={@editable}
        field={@field}
        label={@label}
        instructions={@instructions}
        class={@class}
        compact={@compact}
        locked={@locked}
        relation
      >
        <:value>{MediaField.asset_name(@image, :image) || Input.value_text(nil)}</:value>
        <div>
          <div class={["input-image", @small && "small", @square && "square", @compact && "compact"]}>
            <MediaField.field
              id={"#{@field.id}-media"}
              type={:image}
              presentation={@opts[:presentation] || :field}
              asset={@image}
              kind="entry_field"
              field={@field.field}
              path={Brando.Utils.get_path_from_field_name(@field.form.name)}
              config_target={MediaField.entry_config(@field, :image)}
              label={@label}
              configure={open_image(@myself)}
              browse={JS.push("browse_image", target: @myself) |> toggle_drawer("#image-picker")}
              remove={JS.push("remove_image", target: @myself)}
            >
              <Input.hidden field={@relation_field} value={@image_id || ""} />
            </MediaField.field>
          </div>
        </div>
      </Primitives.field_base>
      <%!-- `click={false}`: this branch only renders when `@editable` is false,
            so `@editable && open_image(...)` could never be anything else. --%>
      <div :if={!@editable} class={["input-image", @small && "small", @square && "square", @compact && "compact"]}>
        <.image_preview
          image={@image}
          field={@field}
          relation_field={@relation_field}
          click={false}
          editable={@editable}
          file_name={@file_name}
          compact={@compact}
        />
      </div>
    </div>
    """
  end

  def open_image(js \\ %JS{}, target) do
    js
    |> JS.push("open_image", target: target)
    |> toggle_drawer("#image-drawer")
  end

  def handle_event("browse_image", _, socket) do
    field = socket.assigns.field

    send_update(BrandoAdmin.Components.ImagePicker,
      id: "image-picker",
      config_target: MediaField.entry_config(field, :image),
      event_target: socket.assigns.myself,
      multi: false,
      selected_images: if(socket.assigns.image_id, do: [socket.assigns.image_id], else: [])
    )

    {:noreply, socket}
  end

  def handle_event("remove_image", _, %{assigns: %{field: %{form: form}}} = socket) do
    path = Brando.Utils.get_path_from_field_name(form.name)

    send_update(BrandoAdmin.Components.Form,
      id: socket.assigns.form_id,
      event: "clear_entry_field_asset",
      asset_type: :image,
      field: socket.assigns.field.field,
      path: path,
      row_key: SubformHelpers.path_row_key(form, path)
    )

    {:noreply, socket}
  end

  def handle_event("open_image", _, socket) do
    field = socket.assigns.field
    field_name = field.field
    form = field.form
    relation_field = socket.assigns.relation_field
    image_id = socket.assigns.image_id

    # Reload the image from DB to ensure we have the latest
    # caption/credits/alt (the changeset data may be stale)
    image =
      if image_id do
        case Brando.Images.get_image(image_id) do
          {:ok, fresh_image} -> fresh_image
          _ -> socket.assigns.image
        end
      else
        socket.assigns.image
      end

    myself = socket.assigns.myself

    path = Brando.Utils.get_path_from_field_name(form.name)
    form_id = socket.assigns.form_id

    # The field is locked for the other editors while its drawer is open;
    # closing the drawer releases it.
    send_update(BrandoAdmin.Components.Form, id: form_id, event: "focus_field", field: field.name)

    # No per-field LiveView upload — uploads go through the sticky
    # UploadManager; the picker is browse/select only.
    send_update(BrandoAdmin.Components.ImagePicker,
      id: "image-picker",
      config_target: {"image", form.data.__struct__, field_name},
      event_target: myself,
      multi: false,
      selected_images: if(image_id, do: [image_id], else: []),
      form_id: form_id
    )

    edit_image = %{
      id: image_id,
      path: path,
      row_key: SubformHelpers.path_row_key(form, path),
      field: field_name,
      relation_field: relation_field,
      schema: form.data.__struct__,
      form_id: form_id,
      image: image
    }

    send_update(BrandoAdmin.Components.Form,
      id: form_id,
      action: :update_edit_image,
      edit_image: edit_image
    )

    {:noreply,
     socket
     |> assign(:path, path)
     |> assign(:form_id, form_id)}
  end

  def handle_event("select_image", %{"id" => selected_image_id}, %{assigns: %{form_id: form_id}} = socket) do
    %{on_change: on_change, field: field} = socket.assigns
    row_path = Brando.Utils.get_path_from_field_name(field.form.name)
    {:ok, image} = Brando.Images.get_image(selected_image_id)

    # The picker stays mounted while its drawer is hidden. Keep its selection
    # aligned with the image currently shown in the (still unsaved) field
    # drawer, rather than leaving the originally persisted image marked.
    send_update(BrandoAdmin.Components.ImagePicker,
      id: "image-picker",
      selected_images: [image.id]
    )

    send_update(BrandoAdmin.Components.Form,
      id: form_id,
      event: "entry_field_upload_complete",
      asset_type: :image,
      field: field.field,
      path: row_path,
      row_key: SubformHelpers.path_row_key(field.form, row_path),
      asset: image
    )

    if on_change do
      path = socket.assigns.path
      field_name = socket.assigns.field.field
      field_path = path ++ [field_name]

      on_change.(%{
        event: "update_entry_relation",
        path: field_path,
        updated_relation: image
      })
    end

    {:noreply, socket}
  end

  @doc """
  Show preview if we have an image with a path
  """
  def image_preview(assigns) do
    type_from_path =
      if assigns.image do
        Brando.Images.Utils.image_type(assigns.image.path)
      end

    assigns =
      assigns
      |> assign(:type, type_from_path)
      |> assign_new(:size, fn -> nil end)
      |> assign_new(:value, fn -> nil end)
      |> assign_new(:editable, fn -> true end)
      |> assign_new(:publish, fn -> false end)
      |> assign_new(:compact, fn -> false end)
      |> assign_new(:image_id, fn ->
        if assigns[:image] do
          assigns[:image].id
        end
      end)

    ~H"""
    <div class="asset-field asset-field--single image-wrapper-compact">
      <Input.input :if={@editable} type={:hidden} field={@relation_field} value={@value || @image_id} publish={@publish} />
      <%= if @image do %>
        <%= if @image.status == :processed do %>
          <Content.image image={@image} size={(@size && @size) || (@editable && :thumb) || :smallest} />
        <% else %>
          <div class="img-placeholder">
            <svg class="spin" xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" width="24" height="24">
              <path fill="none" d="M0 0h24v24H0z" /><path d="M5.463 4.433A9.961 9.961 0 0 1 12 2c5.523 0 10 4.477 10 10 0 2.136-.67 4.116-1.81 5.74L17 12h3A8 8 0 0 0 6.46 6.228l-.997-1.795zm13.074 15.134A9.961 9.961 0 0 1 12 22C6.477 22 2 17.523 2 12c0-2.136.67-4.116 1.81-5.74L7 12H4a8 8 0 0 0 13.54 5.772l.997 1.795z" />
            </svg>
          </div>
        <% end %>
        <div :if={@editable} class="image-info">
          <div :if={!@compact} class="info-wrapper">
            <div class="filename">{@file_name}</div>
            <div class="dims">{@image.width}&times;{@image.height}</div>
            <div :if={Brando.Images.text(@image, :title, nil)} class="title">
              ● {Brando.Images.text(@image, :title, nil)}
            </div>
          </div>
          <button class="btn btn--sm" type="button" phx-click={@click}>
            {gettext("Edit image")}
          </button>
        </div>
      <% else %>
        <div class="img-placeholder">
          <.icon name="image" />
        </div>

        <div :if={@editable} class="image-info">
          <span :if={!@compact}>{gettext("No image associated with field")}</span>
          <button class="btn btn--sm" type="button" phx-click={@click} phx-value-id={"edit-image-#{@field.id}"}>
            {gettext("Add image")}
          </button>
        </div>
      <% end %>
    </div>
    """
  end
end
