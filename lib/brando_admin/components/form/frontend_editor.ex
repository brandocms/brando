defmodule BrandoAdmin.Components.Form.FrontendEditor do
  @moduledoc """
  The entry form in frontend edit mode: one block or one field of the entry,
  edited from a sidebar on the published page
  (`BrandoAdmin.FrontendEdit.EditorLive`).

  The form keeps all of its machinery — the block field's op store, media
  pickers and drawers, multi-user block sync, saving through the entry's
  context — and only changes what it shows and where previews go:

    * only the block field holding the selected block is shown, and in it only
      the root holding it, narrowed down to the block (see `focus/2`);
    * the entry's own fields are not shown and not submitted, so a save
      writes the block changes alone — or, for a field (`frontend_edit.input`),
      only that field's input is shown and submitted;
    * preview HTML goes to the page in the parent window, through the
      editor's LiveView (`{:frontend_edit, message}`), not to a live-preview
      session;
    * drafts and pending translations are not opened here; they belong to
      the full editor.
  """
  use BrandoAdmin, :component
  use Gettext, backend: Brando.Gettext

  import Ecto.Changeset, only: [apply_changes: 1, get_assoc: 2, traverse_errors: 2]

  alias Brando.Villain.StoredMedia
  alias BrandoAdmin.Components.FilePicker
  alias BrandoAdmin.Components.Form.Agents
  alias BrandoAdmin.Components.Form.BlockField
  alias BrandoAdmin.Components.Form.Fieldset
  alias BrandoAdmin.Components.Form.FileDrawer
  alias BrandoAdmin.Components.Form.ImageDrawer
  alias BrandoAdmin.Components.Form.Input.Blocks.TipTapLinkDialog
  alias BrandoAdmin.Components.Form.LooseRows
  alias BrandoAdmin.Components.Form.Primitives
  alias BrandoAdmin.Components.Form.Rows
  alias BrandoAdmin.Components.Form.SharedText
  alias BrandoAdmin.Components.Form.Translation
  alias BrandoAdmin.Components.Form.VideoDrawer
  alias BrandoAdmin.Components.ImagePicker
  alias BrandoAdmin.Components.VideoPicker

  @doc false
  # Once, on the first update with a `frontend_edit` focus.
  def init(%{assigns: %{frontend_edit: %{}, frontend_edit_ready?: true}} = socket), do: socket

  def init(%{assigns: %{frontend_edit: %{}}} = socket) do
    socket
    # Blocks render their preview HTML only while a preview is open.
    |> assign(:live_preview_active?, true)
    |> assign(:live_preview_cache_key, "frontend-edit:" <> socket.assigns.id)
    |> assign(:save_redirect_target, :self)
    |> assign(:frontend_edit_ready?, true)
  end

  def init(socket), do: socket

  @doc """
  Runs `fun` on the socket outside frontend edit mode and returns the socket
  untouched inside it, for form setup that belongs to the full editor only.
  """
  def unless_frontend(%{assigns: %{frontend_edit: %{}}} = socket, _fun), do: socket
  def unless_frontend(socket, fun), do: fun.(socket)

  @doc "Whether the form is in frontend edit mode."
  def frontend?(%{assigns: %{frontend_edit: %{}}}), do: true
  def frontend?(_), do: false

  @doc "Where the form goes after a save: nowhere, in frontend edit mode."
  def save_target(%{assigns: %{frontend_edit: %{}}}), do: :self
  def save_target(_socket), do: :listing

  @doc "A block's new preview HTML, for the page to patch in place."
  def update_block(payload), do: notify({:update_block, payload})

  @doc """
  Renders each block field from the collected changeset, as the page shows
  it in edit mode, for changes a single block cannot be patched with.
  """
  def replace_fields(socket, changeset, mode) do
    %{schema: schema, block_map: block_map} = socket.assigns
    id = Ecto.Changeset.get_field(changeset, :id)

    block_fields =
      Enum.flat_map(block_map, fn {name, _, _, _} ->
        [name, :"entry_#{name}", :"rendered_#{name}", :"rendered_#{name}_at"]
      end)

    entry = changeset |> apply_changes() |> Map.drop(block_fields) |> StoredMedia.read()

    for {name, _block_module, _entry_blocks, _opts} <- block_map do
      # In edit mode, as the page was rendered: embedded fragments keep their
      # own markers. Nothing rendered here is stored.
      html =
        Brando.FrontendEdit.with_active(fn ->
          changeset
          |> get_assoc(:"entry_#{name}")
          |> Brando.Utils.apply_changes_recursively()
          |> StoredMedia.read()
          |> Brando.Villain.parse(entry, annotate_blocks: true)
          |> IO.iodata_to_binary()
        end)

      key = Brando.FrontendEdit.field_key(schema, id, name)
      notify({:replace_field, %{key: key, html: html, media: mode == :live_preview_reload}})
    end

    :ok
  end

  @doc """
  An entry field changed in the form. In field mode the page shows the new
  value at once, each place as it printed it (`Fields.printed/3`); blocks
  reading the field follow with the next preview render (`replace_fields/3`).
  """
  def field_changed(%{assigns: %{frontend_edit: %{input: field} = frontend_edit}} = socket) when not is_nil(field) do
    entry = Ecto.Changeset.apply_changes(socket.assigns.form.source)
    notify(:dirty)

    printed = Brando.FrontendEdit.Fields.printed(entry, field, frontend_edit.kinds)
    notify({:entry_field, %{key: frontend_edit.target, printed: printed}})
  end

  def field_changed(%{assigns: %{frontend_edit: %{}}}), do: notify(:dirty)
  def field_changed(_socket), do: :ok

  # What the form tells of its saves, to the editor's LiveView. Each returns the socket, and
  # says nothing outside frontend edit mode.

  @doc "A save has started."
  def saving(socket), do: tell(socket, :saving)

  @doc "How a save went, by the context's answer to it."
  def stored(socket, {:ok, entry}), do: tell(socket, {:saved, entry})
  def stored(socket, {:error, {:source_controlled, _paths}}), do: tell(socket, {:save_failed, :source_controlled})

  def stored(socket, {:error, %Ecto.Changeset{} = changeset}),
    do: tell(socket, {:save_failed, {:invalid, changeset |> traverse_errors(& &1) |> Map.keys()}})

  def stored(socket, {:error, reason}), do: tell(socket, {:save_failed, reason})

  @doc """
  The save stored the entry but not its HTML: a block template failed. `lines` name each
  block and its error.
  """
  def render_failed(socket, lines), do: tell(socket, {:render_failed, lines})

  @doc """
  A colleague has deleted blocks the sidebar can be about, or one is back. What its editor
  had written is kept where the edit session stores drafts.
  """
  def deleted(socket, %{text?: text?} = block),
    do: tell(socket, {:deleted, %{block | text?: text? and SharedText.stores?(socket)}})

  def deleted(socket, deleted), do: tell(socket, {:deleted, deleted})

  defp tell(socket, message), do: tap(socket, &if(frontend?(&1), do: notify(message)))

  defp notify(message), do: send(self(), {:frontend_edit, message})

  @doc """
  The focus a block field renders with: the selected root, its ancestors
  down to the selected block, and the block. Other block fields of the entry
  get an empty focus — they stay mounted, as saving collects every field.
  """
  def focus(%{field: field} = frontend_edit, field) when not is_nil(field),
    do: %{target: frontend_edit.target, root: frontend_edit.root, path: frontend_edit.path}

  def focus(_frontend_edit, _field), do: %{target: nil, root: nil, path: []}

  defp input(form_blueprint, field), do: Brando.Blueprint.Forms.get_field(field, form_blueprint)

  def render(assigns) do
    ~H"""
    <div class="frontend-edit-form-wrapper">
      <.live_component
        module={Agents}
        id={"#{@id}-agents"}
        schema={@schema}
        entry_id={@entry.id}
        current_user={@current_user}
        read_generation={@read_generation}
      />
      <div
        id={"#{@id}-el"}
        class="brando-form frontend-edit-form"
        phx-hook="Brando.Form"
        data-text-session={@text_session || nil}
        data-text-unavailable={
          @text_session && gettext("Could not collect the shared text. Nothing was saved. Try saving again.")
        }
        data-collection-unavailable={@text_session && gettext("Could not collect the shared text. Please try again.")}
        data-text-mixed={@text_session && SharedText.mixed_inputs(@id)}
        data-deliver-topic={@deliver_topic}
        data-entry-id={@entry_id}
        data-draft-enabled={@holds_typing? && "true"}
        data-draft-form-id={@id}
        data-draft-leave-message={BrandoAdmin.Components.Form.leave_message()}
        data-line-lost={BrandoAdmin.Components.Form.DraftRecovery.line_lost()}
        data-page-over={BrandoAdmin.Components.Form.DraftRecovery.page_over()}
        data-page-anew={gettext("Load it anew")}
      >
        <span id={"#{@id}-draft-capture"} data-draft-capture phx-target={@myself} hidden></span>
        <span id={"#{@id}-save-source"} data-save-source phx-target={@myself} hidden></span>
        <span id={"#{@id}-push-source"} data-push-source phx-hook="Brando.PushSource" hidden></span>
        <div class="form-content">
          <.live_component module={FilePicker} id="file-picker" current_user={@current_user} />
          <.live_component module={ImagePicker} id="image-picker" current_user={@current_user} upload_in_form? />
          <.live_component module={VideoPicker} id="video-picker" current_user={@current_user} />
          <.live_component module={TipTapLinkDialog} id="tiptap-link-dialog" />

          <FileDrawer.render
            file_changeset={@file_changeset}
            myself={@myself}
            schema={@schema}
            edit_file={@edit_file}
            processing={@processing}
          />

          <ImageDrawer.render
            image_changeset={@image_changeset}
            myself={@myself}
            schema={@schema}
            edit_image={@edit_image}
            processing={@processing}
          />

          <ImageDrawer.editor edit_image={@edit_image} myself={@myself} />

          <VideoDrawer.render
            video_changeset={@video_changeset}
            myself={@myself}
            schema={@schema}
            edit_video={@edit_video}
          />

          <div class="form-over">
            <div>
              <LooseRows.notice id={"#{@id}-loose-rows"} rows={@loose_rows} late={@late_text} target={@myself} />
            </div>
          </div>

          <%!-- The entry's own fields are edited in the full editor. The form
                is still submitted, as saving runs through it, but with no
                fields in it the save changes only the blocks. --%>
          <.form
            id={"#{@id}_form"}
            class="main-form"
            for={@form}
            phx-target={@myself}
            phx-submit="save"
            data-save-event="save_form"
            phx-change="validate"
            phx-auto-recover="recover_form"
          >
            <input type="hidden" name={"#{@form.name}[#{:__force_change}]"} phx-debounce="0" />
            <input :if={@draft_token} type="hidden" name="__entry_draft" value={@draft_token} />
            <input type="hidden" name="__entry_operation" id={"#{@id}-operation"} phx-update="ignore" />
            <div style="display:none">
              <.live_file_input upload={@uploads[:image_editor_upload]} />
            </div>
            <.live_component module={Rows.Page} id={"#{@id}-rows"} form={@form} />
            <%!-- Field mode: the one input, as the admin form renders it. --%>
            <Fieldset.render
              :if={@frontend_edit[:input]}
              id={"#{@id}-frontend-field"}
              relations={Brando.Blueprint.Relations.__relations__(@schema)}
              form={@form}
              fieldset={%Brando.Blueprint.Forms.Fieldset{fields: [input(@form_blueprint, @frontend_edit.input)]}}
              current_user={@current_user}
              form_cid={@myself}
              form_id={@id}
              read_generation={@read_generation}
              source_locked={Translation.locked?(@translation)}
            />
          </.form>

          <BrandoAdmin.Components.Form.drawer_recovery_form
            id={@id}
            myself={@myself}
            type={@editing_drawer_type}
            resource_id={@editing_resource_id}
            field={@editing_field}
            path={@editing_path}
            schema={@editing_schema}
            changes={@editing_drawer_changes}
          />

          <.live_component
            :for={{block_field, block_module, entry_blocks, field_opts} <- @block_map || []}
            :if={@has_blocks?}
            :key={block_field}
            module={BlockField}
            block_module={block_module}
            block_field={block_field}
            form_name={@form.name}
            named_form={@form_blueprint.name}
            opts={field_opts}
            hidden={false}
            focus={focus(@frontend_edit, block_field)}
            id={"#{@id}-blocks-#{block_field}"}
            entry={@entry_for_blocks}
            entry_blocks={entry_blocks}
            templates={[]}
            current_user={@current_user}
            form_id={@id}
            live_preview_active?={@live_preview_active?}
            live_preview_cache_key={@live_preview_cache_key}
            source_locked={Translation.locked?(@translation)}
            source_url={Translation.source_url(@translation)}
          />
        </div>

        <footer class="frontend-edit-actions">
          <p class="frontend-edit-status" role="status" aria-live="polite">
            <%= cond do %>
              <% @processing -> %>
                {gettext("Saving…")}
              <% @frontend_status[:dirty?] -> %>
                <span class="frontend-edit-status-dot is-dirty" aria-hidden="true"></span>{gettext("Unsaved changes")}
              <% @frontend_status[:saved?] -> %>
                <.icon name="circle-check" />{gettext("Saved")}
              <% !@frontend_status[:gone?] -> %>
                {gettext("Changes show on the page as you type")}
              <% true -> %>
            <% end %>
          </p>
          <Primitives.submit_button
            processing={@processing}
            form_id={@id}
            label={gettext("Save")}
            shortcut={%{key: "S"}}
            icon="check"
            class="btn btn--lg btn--save submit-button"
          />
        </footer>
      </div>
    </div>
    """
  end
end
