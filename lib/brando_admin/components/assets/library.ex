defmodule BrandoAdmin.Components.Assets.Library do
  @moduledoc """
  The inline folder browser and listing shared by the media libraries.
  Each LiveView supplies its upload and import controls and handles the events.
  """
  use BrandoAdmin, :component
  use Gettext, backend: Brando.Gettext

  alias BrandoAdmin.Authorization
  alias BrandoAdmin.Components.Assets.FileBrowser
  alias BrandoAdmin.Components.Assets.SortByUse
  alias BrandoAdmin.Components.Content
  alias BrandoAdmin.LiveView.AssetListHelpers

  attr :asset_type, :atom, values: [:file, :image, :video], required: true
  attr :schema, :atom, required: true
  attr :current_user, :map, required: true
  attr :uri, URI, required: true
  attr :params, :map, required: true
  attr :root_name, :string, required: true
  attr :empty_title, :string, required: true
  attr :empty_description, :string, default: nil
  attr :extra_selection_actions, :list, default: []

  attr :upload_root, :string, required: true
  attr :root_folder_ids, :list, required: true
  attr :current_folder, :string, required: true
  attr :breadcrumbs, :list, required: true
  attr :recent_folders, :list, required: true
  attr :child_folders, :list, required: true
  attr :show_new_folder_form, :boolean, required: true
  attr :new_folder, :string, required: true
  attr :all_folders?, :boolean, required: true
  attr :visible_count, :integer, required: true
  attr :clipboard_ids, :list, required: true
  attr :sweep, :map, required: true
  attr :sweep_result, :map, required: true
  attr :unused_count, :integer, required: true
  attr :deleting_unused?, :boolean, required: true

  slot :inner_block, required: true

  def listing(assigns) do
    ~H"""
    <.live_component
      module={FileBrowser}
      id={browser_id(@asset_type)}
      mode={:inline}
      root_name={@root_name}
      upload_root={@upload_root}
      current_folder={@current_folder}
      breadcrumbs={@breadcrumbs}
      recent_folders={@recent_folders}
      child_folders={@child_folders}
      show_new_folder_form={@show_new_folder_form}
      new_folder={@new_folder}
      go_root_event="assets_go_root"
      go_folder_event="assets_go_folder"
      go_parent_event="assets_go_parent"
      go_recent_event="assets_go_recent"
      enable_folder_drop={Authorization.allowed?(:update, @schema)}
      allow_new_folder={Authorization.allowed?(:update, @schema)}
      folder_drop_event="assets_move_selected_to_folder"
      show_new_folder_event="assets_show_new_folder_form"
      cancel_new_folder_event="assets_cancel_new_folder_form"
      create_folder_event="assets_create_folder"
      main_id={browser_id(@asset_type) <> "-main"}
      {if @asset_type == :image, do: %{folders_description: gettext("Browse this location")}, else: %{}}
    >
      <:main_header>
        <div class="image-picker-main-header">
          <h3>{folder_title(@asset_type, @current_folder, @all_folders?)}</h3>
          <div class="image-picker-main-actions">
            <span>{SortByUse.count_label(@asset_type, @visible_count)}</span>
            <span :if={@clipboard_ids != []} class="clipboard-status">
              {gettext("Cut queue")}: {length(@clipboard_ids)}
            </span>
            {render_slot(@inner_block)}
            <SortByUse.sort_button
              :if={
                @visible_count > 0 and sortable_folder?(@asset_type, @params, @current_folder) and
                  !AssetListHelpers.unused_filter?(@params) and
                  !AssetListHelpers.search_active?(@params, @schema) and
                  Authorization.allowed?(:update, @schema)
              }
              asset_type={@asset_type}
            />
            <SortByUse.delete_unused_button
              :if={
                AssetListHelpers.unused_filter?(@params) and @unused_count > 0 and
                  Authorization.allowed?(:delete, @schema)
              }
              asset_type={@asset_type}
              count={@unused_count}
              busy={@deleting_unused?}
            />
            <button
              :if={@clipboard_ids != [] and Authorization.allowed?(:update, @schema)}
              type="button"
              class="folder-action"
              phx-click="assets_paste_selected"
            >
              {gettext("Paste")}
            </button>
            <button :if={@clipboard_ids != []} type="button" class="folder-action" phx-click="assets_clear_clipboard">
              {gettext("Clear")}
            </button>
          </div>
        </div>
      </:main_header>

      <SortByUse.result :if={@sweep_result} asset_type={@asset_type} result={@sweep_result} />
      <SortByUse.modal :if={@sweep} sweep={@sweep} />

      <.live_component
        module={Content.List}
        id={AssetListHelpers.listing_id(@schema)}
        schema={@schema}
        current_user={@current_user}
        uri={@uri}
        params={AssetListHelpers.list_params(@params, @root_folder_ids)}
        listing={:default}
        saved_views={false}
        hidden_filters={[:folder_id, :folder_path]}
        empty_title={@empty_title}
        empty_description={@empty_description || gettext("Choose a folder or adjust your search.")}
        extra_selection_actions={selection_actions(@schema, @extra_selection_actions)}
      />
    </.live_component>
    """
  end

  defp browser_id(asset_type), do: "assets-#{asset_type}-browser"

  defp folder_title(_, _, true), do: gettext("All folders")
  defp folder_title(:image, "", _), do: gettext("Root folder")
  defp folder_title(_, "", _), do: gettext("Library root")
  defp folder_title(_, folder, _), do: Path.basename(folder)

  defp sortable_folder?(:image, _params, folder), do: folder != ""
  defp sortable_folder?(_, params, folder), do: AssetListHelpers.folder_listed?(params, folder)

  defp selection_actions(schema, extra) do
    if Authorization.allowed?(:update, schema),
      do: [%{event: "assets_cut_selected", label: gettext("Cut selected")} | extra],
      else: []
  end
end
