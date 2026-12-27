defmodule BrandoAdmin.Components.Form.MetaDrawer do
  @moduledoc false
  use BrandoAdmin, :component
  use Gettext, backend: Brando.Gettext

  alias Brando.AI.FieldAction
  alias BrandoAdmin.Components.Content
  alias BrandoAdmin.Components.Form.FieldActions
  alias BrandoAdmin.Components.Form.Input
  alias BrandoAdmin.Components.Form.MetaPreviews
  alias BrandoAdmin.Components.Form.Primitives
  alias BrandoAdmin.Components.Form.StructuredData
  alias Phoenix.LiveView.JS

  # prop form, :form, required: true
  # prop blueprint, :any, required: true
  # prop status, :atom, default: :closed
  # prop close, :event

  # The meta title and description take the options and AI actions of the
  # Blueprint's input for them (a hidden input, usually), and the site
  # prompt's Generate (`Brando.AI.FieldAction.for_field/3`).
  def config(schema, blueprint, current_user) do
    {title_actions, _, title_opts} = FieldAction.for_field(schema, blueprint, :meta_title)
    {description_actions, _, description_opts} = FieldAction.for_field(schema, blueprint, :meta_description)
    structured_data? = structured_data?(schema)

    %{
      schema: schema,
      tabs: tabs(structured_data?),
      structured_data?: structured_data?,
      title_opts: Primitives.lock_opts(title_opts, current_user),
      title_actions: title_actions,
      description_opts: Primitives.lock_opts(description_opts, current_user),
      description_actions: description_actions
    }
  end

  def render(assigns) do
    assigns =
      assigns
      |> assign_new(:form_id, fn -> nil end)
      |> assign_new(:config, fn -> config(schema_from_assigns(assigns), assigns[:blueprint], assigns[:current_user]) end)
      |> assign_new(:entry_id, fn -> Brando.Utils.try_path(assigns, [:form, :source, :data, :id]) end)

    ~H"""
    <Content.drawer
      id={@id}
      class="meta-drawer"
      title={gettext("Meta properties")}
      close={@close}
      icon="file-search"
      workspace
      editor
      narrow
    >
      <:info>
        <nav class="pill-tabs pill-tabs--small meta-drawer-tabs" aria-label={gettext("Meta sections")}>
          <button
            :for={{tab, label} <- @config.tabs}
            id={"#{@id}-tab-#{tab}"}
            type="button"
            aria-pressed={to_string(tab == "meta")}
            data-testid={"meta-tab-#{tab}"}
            phx-click={show_tab(@id, tab, @config.tabs)}
          >
            {label}
          </button>
        </nav>
        <p id={"#{@id}-meta-info"}>
          {gettext("The title, description and image that search engines and social media show for this entry.")}
        </p>
        <p id={"#{@id}-previews-info"} hidden>
          {gettext(
            "How this entry's page looks when it is found in search, shared, or read by AI tools as Markdown. The cards follow your edits; the address and the Markdown follow the last save."
          )}
        </p>
        <p :if={@config.structured_data?} id={"#{@id}-structured-data-info"} hidden>
          {gettext(
            "The structured data (JSON-LD) this entry's page gives search engines, checked against what Google requires and recommends. Select a node to see where its properties come from."
          )}
        </p>
      </:info>
      <div id={"#{@id}-previews-pane"} class="meta-drawer-previews" hidden>
        <.live_component
          module={MetaPreviews}
          id={"#{@id}-previews"}
          form={@form}
          schema={@config.schema}
          entry_id={@entry_id}
        />
      </div>
      <div
        :if={@config.structured_data?}
        id={"#{@id}-structured-data-pane"}
        class="meta-drawer-structured-data"
        hidden
      >
        <.live_component
          module={StructuredData}
          id={"#{@id}-structured-data"}
          schema={@config.schema}
          entry_id={@entry_id}
          open={@close |> JS.exec("phx-click", to: "##{@id}-tab-structured-data")}
        />
      </div>
      <div id={"#{@id}-meta-fields"} class="meta-drawer-fields drawer-fields">
        <div class="brando-input">
          <Input.text
            field={@form[:meta_title]}
            opts={@config.title_opts}
            ai_actions={@config.title_actions}
            ai_panel={FieldActions.id(@form[:meta_title], :meta)}
            target={@form_cid}
            form_id={@form_id}
            current_user={@current_user}
            label={gettext("Meta title")}
            instructions={gettext("Keep it under 70 characters, with the words people search for.")}
          />
        </div>

        <div class="brando-input">
          <Input.textarea
            field={@form[:meta_description]}
            opts={@config.description_opts}
            ai_actions={@config.description_actions}
            ai_panel={FieldActions.id(@form[:meta_description], :meta)}
            target={@form_cid}
            form_id={@form_id}
            current_user={@current_user}
            label={gettext("Meta description")}
            instructions={gettext("Around 155 characters. Longer descriptions are cut short in search results.")}
          />
        </div>

        <div class="brando-input">
          <Input.text
            field={@form[:meta_canonical_url]}
            target={@form_cid}
            label={gettext("Canonical URL")}
            placeholder="https://"
            instructions={
              gettext(
                "Leave empty to use this page's own address. Fill in the full address of the original when this content was first published elsewhere."
              )
            }
          />
        </div>

        <div class="brando-input">
          <Input.toggle
            field={@form[:meta_nosnippet]}
            label={gettext("No snippet")}
            instructions={
              gettext(
                "Search engines show no text from this page under its title, and Google leaves it out of AI Overviews and AI Mode."
              )
            }
          />
        </div>

        <div class="brando-input">
          <Input.number
            field={@form[:meta_max_snippet]}
            label={gettext("Snippet length")}
            placeholder={gettext("No limit")}
            instructions={
              gettext(
                "The most characters search engines and AI answers may quote from this page. Empty leaves it to them; 0 means none."
              )
            }
          />
        </div>

        <div class="brando-input">
          <.live_component
            module={Input.Image}
            id={"#{@form.id}-meta-image"}
            field={@form[:meta_image]}
            relation_field={@form[:meta_image_id]}
            current_user={@current_user}
            label={gettext("Meta image")}
            instructions={gettext("Shown when this entry is shared, in place of its cover image.")}
          />
        </div>
      </div>
    </Content.drawer>
    """
  end

  # The inspector explains a blueprint's json_ld_schema, so it shows for
  # blueprints that declare one.
  defp structured_data?(schema) when is_atom(schema) and not is_nil(schema), do: Brando.JSONLD.Graph.has_json_ld?(schema)
  defp structured_data?(_schema), do: false

  defp tabs(structured_data?) do
    [{"meta", gettext("Meta tags")}, {"previews", gettext("Previews")}] ++
      if(structured_data?, do: [{"structured-data", gettext("Structured data")}], else: [])
  end

  # Tabs switch on the client: the panes stay mounted, so the meta fields keep
  # their input. The commands are sticky, so they survive the form's patches.
  # Previews and Structured data widen the drawer and load on opening.
  defp show_tab(id, tab, tabs) do
    tabs
    |> Enum.reduce(%JS{}, fn {other, _label}, js ->
      if other == tab do
        js
        |> JS.show(to: "##{pane_id(id, other)}")
        |> JS.show(to: "##{id}-#{other}-info")
        |> JS.set_attribute({"aria-pressed", "true"}, to: "##{id}-tab-#{other}")
      else
        js
        |> JS.hide(to: "##{pane_id(id, other)}")
        |> JS.hide(to: "##{id}-#{other}-info")
        |> JS.set_attribute({"aria-pressed", "false"}, to: "##{id}-tab-#{other}")
      end
    end)
    |> JS.remove_class("structured-data-open previews-open", to: "##{id}")
    |> open_tab(id, tab)
  end

  defp open_tab(js, _id, "meta"), do: js

  defp open_tab(js, id, tab) do
    js
    |> JS.add_class("#{tab}-open", to: "##{id}")
    |> JS.push("load", target: "##{id}-#{tab}")
  end

  defp pane_id(id, "meta"), do: "#{id}-meta-fields"
  defp pane_id(id, tab), do: "#{id}-#{tab}-pane"

  defp schema_from_assigns(assigns) do
    Brando.Utils.try_path(assigns, [:form, :source, :data, :__struct__])
  end
end
