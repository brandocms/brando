defmodule BrandoAdmin.Components.Form.Input do
  @moduledoc false
  use BrandoAdmin, :component
  use BrandoAdmin.Translator
  # use Phoenix.HTML

  use Gettext, backend: Brando.Gettext

  import BrandoAdmin.Components.Content.List.Row, only: [status_circle: 1]

  alias Brando.Type.I18nString
  alias BrandoAdmin.Components.AIAction
  alias BrandoAdmin.Components.Form.AltTextSuggestion
  alias BrandoAdmin.Components.Form.FieldActions
  alias BrandoAdmin.Components.Form.Input.Options
  alias BrandoAdmin.Components.Form.Primitives
  alias BrandoAdmin.Components.Form.RichTextAI

  # prop current_user, :any
  # prop form, :any
  # prop field, :any
  # prop label, :any
  # prop placeholder, :any
  # prop instructions, :any
  # prop opts, :list, default: []
  # prop uploads, :any
  # prop type, :any

  # data component_module, :any
  # data component_opts, :any
  # data component_id, :string

  ##
  ## Form inputs (function components)

  alias Phoenix.HTML.FormField
  alias Phoenix.LiveView.JS

  def checkbox(assigns) do
    assigns = prepare_input_component(assigns)

    assigns =
      assign(assigns,
        text: assigns.opts[:text]
      )

    ~H"""
    <Primitives.field_base
      field={@field}
      label={@label}
      instructions={@instructions}
      class={@class}
      compact={@compact}
      locked={@locked}
    >
      <:value>{checked_text(@field, :checkbox)}</:value>
      <div class={["check-wrapper", @compact && "small"]}>
        <.input type={:checkbox} field={@field} />
        <%!-- Draws the box. Presence shows on the field's own label, whose
              slot has the same id, as the toggle's switch label does. --%>
        <Primitives.label
          field={@field}
          class={[
            "control-label",
            @compact && "small",
            @text in [nil, ""] && "no-text"
          ]}
          skip_presence
        >
          {@text}
        </Primitives.label>
      </div>
    </Primitives.field_base>
    """
  end

  def code(assigns) do
    assigns = prepare_input_component(assigns)

    ~H"""
    <Primitives.field_base
      field={@field}
      label={@label}
      instructions={@instructions}
      class={@class}
      compact={@compact}
      locked={@locked}
    >
      <:value>{value_text(@field.value)}</:value>
      <div
        id={"#{@field.id}-code"}
        class="code-editor"
        phx-hook="Brando.CodeEditor"
        data-value={@field.value || ""}
      >
        <.input type={:textarea} field={@field} phx-debounce={Access.get(@opts, :debounce, 300)} />
        <div id={"#{@field.id}-code-editor"} phx-update="ignore">
          <div class="editor"></div>
        </div>
      </div>
    </Primitives.field_base>
    """
  end

  def color(assigns) do
    assigns =
      assigns
      |> prepare_input_component()
      |> assign(:opacity, Keyword.get(assigns.opts, :opacity, false))
      |> assign(:picker, Keyword.get(assigns.opts, :picker, true))
      |> assign(:palette_id, Keyword.get(assigns.opts, :palette_id))

    assigns = assign(assigns, :value, value_or_default(assigns))
    assigns = assign_new(assigns, :palette_colors, fn -> palette_colors(assigns.palette_id) end)

    ~H"""
    <Primitives.field_base
      field={@field}
      label={@label}
      instructions={@instructions}
      class={@class}
      compact={@compact}
      locked={@locked}
    >
      <:value>{value_text(@value)}</:value>
      <div
        id={"#{@field.id}-color-picker"}
        phx-hook="Brando.ColorPicker"
        data-input={"##{@field.id}"}
        data-color={@value}
        data-opacity={@opacity}
        data-picker={@picker}
        data-palette={@palette_colors}
        data-stored={@field.value || ""}
      >
        <div class="picker">
          <.input type={:hidden} field={@field} value={@value} />
          <div id={"#{@field.id}-color-picker-target"} phx-update="ignore" class="picker-target">
            <div class="circle-and-hex">
              <span class="circle tiny"></span>
              <span class="color-hex"></span>
              <button type="button" class="clear-color">
                <.icon name="circle-x" />
              </button>
            </div>
          </div>
        </div>
      </div>
    </Primitives.field_base>
    """
  end

  @doc false
  def palette_colors(palette_id) when palette_id in [nil, ""], do: nil

  def palette_colors(palette_id) do
    case Enum.find(Brando.Cache.Palettes.get(), &(to_string(&1.id) == to_string(palette_id))) do
      nil -> nil
      palette -> palette.colors |> Enum.map(& &1.hex_value) |> Enum.uniq() |> Enum.join(",")
    end
  end

  @doc """
  A field's value as text, for `Primitives.field_base/1`'s `:value`: read
  out with the label while the field's controls are inert. "Not set" for an
  empty value, a list joined with commas.
  """
  def value_text(value) when value in [nil, "", []], do: gettext("Not set")
  def value_text(values) when is_list(values), do: Enum.map_join(values, ", ", &to_string/1)
  def value_text(%DateTime{} = datetime), do: Calendar.strftime(datetime, "%Y-%m-%d %H:%M %Z")
  def value_text(%NaiveDateTime{} = datetime), do: Calendar.strftime(datetime, "%Y-%m-%d %H:%M")
  def value_text(value), do: to_string(value)

  defp checked_text(field, kind) do
    case {Phoenix.HTML.Form.normalize_value("checkbox", field.value), kind} do
      {true, :checkbox} -> pgettext("checkbox state", "Checked")
      {false, :checkbox} -> pgettext("checkbox state", "Not checked")
      {true, :toggle} -> gettext("On")
      {false, :toggle} -> gettext("Off")
    end
  end

  # The label of the option `field` holds, as text; a radio's is translated
  # by the schema, as `radio_opt/1` shows it
  defp option_text(field, options) do
    case Enum.find(options, &(to_string(&1.value) == to_string(field.value))) do
      nil -> value_text(nil)
      %{label: label} -> field.form.source.data.__struct__ |> radio_label(label) |> Options.label_text()
    end
  end

  # An input's `default:` is for an entry or a row that isn't stored yet, in a
  # field nobody has been in. After that, empty is what someone chose. Nobody
  # clears a locked input: it has its default while empty, as a save gives it one
  # (`LockedFields`). It is only drawn: `data-stored` tells the page what there is.
  defp value_or_default(%{field: %FormField{value: nil, field: name, form: form}, opts: opts, locked: locked}),
    do: if(locked or not (stored?(form) or posted?(form, name)), do: get_default(opts))

  defp value_or_default(%{field: field}), do: field.value

  defp stored?(%{data: %{__meta__: %{state: state}}}), do: state != :built
  defp stored?(%{data: %{id: id}}), do: not is_nil(id)
  # A row without a key says nowhere whether it is stored: one that holds anything
  # is. Each cast makes it a new one of what was posted, which a stored one has been.
  defp stored?(%{data: %schema{} = data}), do: data != struct(schema)
  defp stored?(_form), do: false

  defp posted?(%{source: %Ecto.Changeset{}, params: %{} = params}, name), do: is_map_key(params, to_string(name))
  defp posted?(_form, _name), do: false

  defp get_default(opts) do
    case Keyword.get(opts, :default) do
      default_fn when is_function(default_fn, 0) -> default_fn.()
      default_val -> default_val
    end
  end

  def date(assigns) do
    assigns = prepare_input_component(assigns)

    assigns =
      assign(assigns,
        value: value_or_default(assigns),
        locale: Gettext.get_locale()
      )

    ~H"""
    <Primitives.field_base
      field={@field}
      label={@label}
      instructions={@instructions}
      class={@class}
      compact={@compact}
      locked={@locked}
    >
      <:value>{value_text(@value)}</:value>
      <div
        id={"#{@field.id}-datepicker"}
        class="datetime-wrapper"
        phx-hook="Brando.DatePicker"
        data-name={@field.name}
        data-locale={@locale}
        data-value={@value || ""}
        data-stored={@field.value || ""}
      >
        <div id={"#{@field.id}-datepicker-flatpickr"} phx-update="ignore">
          <button type="button" class="clear-datetime">
            {gettext("Clear")}
          </button>
          <.input type={:hidden} field={@field} value={@value} class="flatpickr" />
        </div>
      </div>
    </Primitives.field_base>
    """
  end

  def datetime(assigns) do
    assigns = prepare_input_component(assigns)

    assigns =
      assign(assigns,
        value: value_or_default(assigns),
        class: assigns.opts[:class],
        locale: Gettext.get_locale(),
        alt_format: assigns.opts[:alt_format],
        # A value stored as text, where a date alone stays as stored until
        # the editor picks a date and time; a typed field casts what the
        # picker writes
        keep_date: assigns.opts[:keep_date] == true
      )

    ~H"""
    <Primitives.field_base
      field={@field}
      label={@label}
      instructions={@instructions}
      class={@class}
      compact={@compact}
      locked={@locked}
    >
      <:value>{value_text(@value)}</:value>
      <div
        id={"#{@field.id}-datetimepicker"}
        class="datetime-wrapper"
        phx-hook="Brando.DateTimePicker"
        data-name={@field.name}
        data-locale={@locale}
        data-alt-format={@alt_format}
        data-keep-date={@keep_date}
        data-value={@value || ""}
        data-stored={@field.value || ""}
      >
        <div id={"#{@field.id}-datetimepicker-flatpickr"} phx-update="ignore">
          <button type="button" class="clear-datetime">
            {gettext("Clear")}
          </button>
          <%!-- The date and the zone share a row that wraps, so a field too
               narrow for both drops the zone instead of cutting the date --%>
          <div class="datetime-value">
            <.input type={:hidden} field={@field} value={@value} class="flatpickr" />
            <div class="timezone">
              <span class="timezone-prefix">&mdash; {gettext("Your timezone is")}:</span> <span data-timezone>Unknown</span>
            </div>
          </div>
        </div>
      </div>
    </Primitives.field_base>
    """
  end

  attr :target, :any, default: nil

  # An entry's email field holds someone else's address, never the editor's
  # login, so it tells the browser and the password managers that look for
  # their own markers (1Password, LastPass, Bitwarden) not to offer to fill it
  # or to sign in: an email input alone reads to them as a login form.
  def email(assigns) do
    assigns = prepare_input_component(assigns)

    ~H"""
    <Primitives.field_base
      field={@field}
      label={@label}
      instructions={@instructions}
      class={@class}
      compact={@compact}
      locked={@locked && :readonly}
    >
      <.input
        type={:email}
        field={@field}
        placeholder={@placeholder}
        readonly={@locked}
        phx-debounce={@debounce}
        phx-target={@target}
        data-watch-focus
        autocomplete="off"
        data-1p-ignore
        data-lpignore="true"
        data-bwignore
        class={["text", @monospace && "monospace"]}
      />
    </Primitives.field_base>
    """
  end

  def number(assigns) do
    assigns = prepare_input_component(assigns)

    ~H"""
    <Primitives.field_base
      field={@field}
      label={@label}
      instructions={@instructions}
      class={@class}
      compact={@compact}
      locked={@locked && :readonly}
    >
      <.input
        type={:number}
        field={@field}
        placeholder={@placeholder}
        readonly={@locked}
        phx-debounce={@debounce}
        class={["text", @monospace && "monospace"]}
      />
    </Primitives.field_base>
    """
  end

  # The field's value is the stored password hash, so it is never rendered:
  # only what was typed into this form goes back into the inputs, which keeps
  # it across re-renders mid-edit. A field left untouched submits blank, and
  # `Brando.Trait.Password` reads that as "keep the current password".
  def password(assigns) do
    confirmation_field = assigns.field.form[:"#{assigns.field.field}_confirmation"]
    value = Primitives.password_value(assigns.field)
    confirmation_value = Primitives.password_value(confirmation_field)

    assigns =
      assigns
      |> prepare_input_component()
      |> assign(:value, value)
      |> assign(:confirmation, Keyword.get(assigns.opts, :confirmation))
      |> assign(:confirmation_field, Map.put(confirmation_field, :value, confirmation_value))
      |> assign(:confirmation_value, confirmation_value)

    ~H"""
    <Primitives.field_base
      field={@field}
      label={@label}
      instructions={@instructions}
      class={@class}
      compact={@compact}
      locked={@locked && :readonly}
    >
      <.input
        type={:password}
        field={@field}
        value={@value}
        placeholder={@placeholder}
        readonly={@locked}
        phx-debounce={@debounce}
        class={["text", @monospace && "monospace"]}
      />
    </Primitives.field_base>
    <%= if @confirmation do %>
      <Primitives.field_base
        field={@confirmation_field}
        label={[@label, " [", gettext("confirm"), "]"]}
        instructions={@instructions}
        class={@class}
        compact={@compact}
        locked={@locked && :readonly}
      >
        <.input
          type={:password}
          field={@confirmation_field}
          value={@confirmation_value}
          placeholder={@placeholder}
          readonly={@locked}
          phx-debounce={@debounce}
          class={["text", @monospace && "monospace"]}
        />
      </Primitives.field_base>
    <% end %>
    """
  end

  def phone(assigns) do
    assigns = prepare_input_component(assigns)

    ~H"""
    <Primitives.field_base
      field={@field}
      label={@label}
      instructions={@instructions}
      class={@class}
      compact={@compact}
      locked={@locked && :readonly}
    >
      <.input
        type={:phone}
        field={@field}
        placeholder={@placeholder}
        readonly={@locked}
        phx-debounce={@debounce}
        class={["text", @monospace && "monospace"]}
      />
    </Primitives.field_base>
    """
  end

  attr :id, :any, default: nil
  attr :opts, :any, default: []
  attr :label, :string
  attr :instructions, :string
  attr :uid, :string
  attr :id_prefix, :string
  attr :field, FormField

  attr :post_choice, :boolean,
    default: false,
    doc: """
    Post the field's value ahead of the radios, so a required group shows its
    error after a failed save with nothing chosen. `Primitives.input/1` (a
    Blueprint form's inputs and a subform row's) sets it. The block editor's
    radios post nothing while none is checked, as its closed config does.
    """

  def radios(assigns) do
    # A function is called with the form, as a select's is. It was otherwise
    # taken for the list: a 2-arity function is enumerable, as a reducer.
    input_options =
      case assigns.opts |> Keyword.get(:options) |> Options.expand() do
        nil -> []
        options_fun when is_function(options_fun, 2) -> options_fun.(assigns.field.form, assigns.opts)
        options -> options
      end

    assigns =
      assigns
      |> prepare_input_component()
      |> assign(:input_options, input_options)
      |> assign_new(:post_choice, fn -> false end)
      |> assign_choice_a11y()

    ~H"""
    <Primitives.field_base
      field={@field}
      label={@label}
      instructions={@instructions}
      class={@class}
      compact={@compact}
      locked={@locked}
    >
      <:value>{option_text(@field, @input_options)}</:value>
      <.posted_choice :if={@post_choice and @input_options != []} field={@field} />
      <div
        :if={@input_options != []}
        class="radios-wrapper"
        role="radiogroup"
        aria-label={group_label(@field, @label)}
        aria-invalid={@aria_invalid}
        aria-describedby={@aria_describedby}
      >
        <div :for={opt <- @input_options} class="form-check">
          <.radio_opt id={@id} opt={opt} field={@field} />
        </div>
      </div>
    </Primitives.field_base>
    """
  end

  # The label `Primitives.field_base/1` shows, which names the group
  defp group_label(field, label) when label in [nil, :hidden], do: Brando.Utils.humanize(to_string(field.field))
  defp group_label(_field, label), do: Options.label_text(label)

  def radio_opt(assigns) do
    id =
      (assigns.id && assigns.id <> "-#{Brando.Utils.slugify(to_string(assigns.opt.value))}") ||
        assigns.field.id <> "-#{Brando.Utils.slugify(to_string(assigns.opt.value))}"

    label = radio_label(assigns.field.form.source.data.__struct__, assigns.opt.label)

    assigns =
      assigns
      |> assign(:id, id)
      |> assign(:checked, to_string(assigns.opt.value) == to_string(assigns.field.value))
      |> assign(:label, label)

    ~H"""
    <label class="form-check-label">
      <input
        type="radio"
        id={@id}
        name={@field.name}
        class="form-check-input"
        value={to_string(@opt.value)}
        checked={@checked}
      />
      <.icon :if={@opt[:icon]} name={@opt[:icon]} />
      <span class="label-text">
        {@label}
      </span>
    </label>
    """
  end

  # A radio's label is text: translated in the schema's domain, as a select's
  # Blueprint options are, and escaped, since options from a function are
  # data. A `{:safe, iodata}` label from code is markup and kept as it is.
  defp radio_label(_schema, {:safe, _} = label), do: label
  defp radio_label(schema, label), do: schema |> g(to_string(label)) |> Phoenix.HTML.safe_to_string()

  @doc """
  A TipTap editor bound to `field`.

  Pass `reset` to get the same revert affordance `override_text/1` has: a button
  that clears the editor back to empty, meaning "inherit the default". Give it
  `default_value` too and the inherited text is shown below the editor, since a
  rich text editor has no placeholder to advertise it with. Both are opt-in —
  most call sites are plain rich text fields with nothing to fall back to.

  `input_form` sets the hidden input's `form` attribute. An editor that is not
  part of the form around it (a popover inside an entry form) points it at an
  id no form has, so its value is neither submitted nor validated with that
  form; whoever renders it reads the value itself.
  """
  def rich_text(assigns) do
    extensions = process_extensions(assigns)
    footnotes = Brando.Blueprint.Forms.Footnotes.config(assigns[:opts] || [])

    assigns =
      assigns
      |> assign(:extensions, extensions)
      |> assign(:footnotes, footnotes)
      |> assign(
        :tiptap_styles,
        Jason.encode!(Brando.Villain.Blocks.TextBlock.Data.normalize_styles((assigns[:opts] || [])[:styles]))
      )
      |> assign(:tiptap_labels, Jason.encode!(BrandoAdmin.Components.Form.Input.RichTextLabels.labels()))
      |> assign_new(:target, fn -> nil end)
      |> assign_new(:reset, fn -> false end)
      |> assign_new(:default_value, fn -> nil end)
      |> assign_new(:input_form, fn -> nil end)
      |> prepare_input_component()
      |> prepare_ai_support()
      |> assign_write_with_ai()

    # An empty TipTap document still serializes to `<p></p>`, so a bare
    # `not in [nil, ""]` would call every untouched field overridden — and would
    # advertise `<p></p>` as the value being inherited.
    assigns =
      assigns
      |> assign(:is_overridden, present_rich_text?(assigns.field.value))
      |> assign(:show_default?, present_rich_text?(assigns.default_value))

    ~H"""
    <Primitives.field_base
      field={@field}
      label={@label}
      instructions={@instructions}
      class={@class}
      compact={@compact}
      locked={@locked && :readonly}
    >
      <:header :if={@field_actions != []}>
        <FieldActions.menu field={@field} actions={@field_actions} target={@target} panel={@ai_panel} />
      </:header>
      <div
        class={["tiptap-wrapper", "input-with-action", @reset && @is_overridden && !@locked && "has-action"]}
        id={"#{@field.id}-rich-text-wrapper"}
      >
        <div
          id={"#{@field.id}-rich-text"}
          phx-hook="Brando.TipTap"
          data-footnote-labels={
            Jason.encode!(%{
              add: gettext("Add footnote"),
              edit: gettext("Edit footnote"),
              numbered: gettext("Edit footnote %{number}", number: "%{number}")
            })
          }
          data-name="TipTap"
          data-tiptap-type="rich_text"
          data-tiptap-extensions={@extensions}
          data-tiptap-styles={@tiptap_styles}
          data-tiptap-labels={@tiptap_labels}
          data-tiptap-label={if @label in [nil, :hidden], do: Brando.Utils.humanize(to_string(@field.field)), else: @label}
          data-tiptap-describedby={"#{@field.id}-error #{@field.id}-tiptap-help"}
          data-tiptap-invalid={to_string(field_invalid?(@field))}
          data-tiptap-required={to_string(field_required?(@field))}
          data-tiptap-readonly={to_string(@locked)}
          data-tiptap-ai={to_string(@write_with_ai?)}
          data-tiptap-field={@field.field}
          data-tiptap-label-mode={@opts[:label_mode] || "compact"}
          data-tiptap-typography={Jason.encode!(Map.new(@opts[:typography] || %{}))}
          data-footnotes={@footnotes && @footnotes.enabled && "true"}
          data-footnote-field={@footnotes && @field.field}
          phx-target={@target}
        >
          <div id={"#{@field.id}-rich-text-target-wrapper"} class="tiptap-target-wrapper" phx-update="ignore">
            <div id={"#{@field.id}-rich-text-target"} class="tiptap-target"></div>
          </div>
          <.input type={:hidden} field={@field} class="tiptap-text" phx-debounce={@debounce} form={@input_form} />
          <span id={"#{@field.id}-tiptap-help"} class="tiptap-sr-only">{@instructions}</span>
        </div>
        <.live_component
          :if={@footnotes}
          module={BrandoAdmin.Components.Form.UnusedNotes}
          id={"#{@field.id}-unused-notes"}
          field={@field.field}
          html={@field.value}
          form_target={@target}
        />
        <%!-- Clearing has to go through the hook: the editor owns the document
              and only syncs *out* to the hidden input, so writing the input
              directly would leave the visible text untouched. --%>
        <button
          :if={@reset && @is_overridden && !@locked}
          type="button"
          class="override-reset-button"
          phx-click={Phoenix.LiveView.JS.dispatch("brando:tiptap:clear", to: "##{@field.id}-rich-text")}
          aria-label={gettext("Reset to default")}
          data-tooltip={gettext("Reset to default")}
        >
          <.icon name="undo-2" />
        </button>
      </div>
      <%!-- The default is rich text itself, so it is rendered as markup rather
            than printed as escaped tags. --%>
      <div :if={@show_default? && !@is_overridden} class="tiptap-inherited-value">
        {@default_value |> HtmlSanitizeEx.basic_html() |> Phoenix.HTML.raw()}
      </div>
      <.live_component
        :if={@field_actions != []}
        module={FieldActions}
        id={@ai_panel}
        field={@field}
        type={:rich_text}
        form_target={@target}
        form_id={@form_id}
      />
    </Primitives.field_base>
    """
  end

  # `<p></p>` is what TipTap serializes an empty document to, and legacy rows
  # hold it verbatim from when captions were rich text. Treat it as empty.
  defp present_rich_text?(value) when is_binary(value) do
    value |> String.replace(~r{<p>\s*(<br\s*/?>)?\s*</p>}, "") |> String.trim() != ""
  end

  defp present_rich_text?(_value), do: false

  defp process_extensions(%{opts: opts}) do
    case Keyword.get(opts, :extensions) do
      extensions when is_list(extensions) ->
        Enum.join(extensions, "|")

      extensions when is_binary(extensions) ->
        extensions

      _ ->
        "all"
    end
  end

  defp process_extensions(_assigns) do
    "all"
  end

  attr :target, :any, default: nil

  def slug(assigns) do
    {prefix, url} = Keyword.get_lazy(assigns.opts, :slug_preview, fn -> slug_preview(assigns.field, assigns.opts) end)

    assigns =
      assigns
      |> prepare_input_component()
      |> assign(:url, url || assigns[:url])
      |> assign_new(:data_slug_for, fn ->
        prepare_slug_for(assigns.field, assigns.opts[:source])
      end)
      |> assign_new(:data_slug_type, fn ->
        (Keyword.get(assigns.opts, :camel_case) && "camel") || "standard"
      end)
      |> assign(:data_slug_prefix, prefix)

    ~H"""
    <Primitives.field_base
      field={@field}
      label={@label}
      instructions={@instructions}
      class={@class}
      compact={@compact}
      locked={@locked && :readonly}
    >
      <.input
        type={:text}
        field={@field}
        class="text monospace"
        phx-hook="Brando.Slug"
        readonly={@locked}
        phx-debounce={@debounce}
        data-slug-for={@data_slug_for}
        data-slug-type={@data_slug_type}
        data-slug-prefix={@data_slug_prefix}
        phx-target={@target}
        data-watch-focus
        autocorrect="off"
        spellcheck="false"
      />
      <%= if @url do %>
        <div class="badge no-case no-border">
          <a href={@url} target="_blank">
            <.icon name="globe" />
          </a>
          {@url}
        </div>
      <% end %>
    </Primitives.field_base>
    """
  end

  attr :field, FormField, required: true

  @doc """
  A language map (an `I18nString`) carried through the form unchanged: one
  hidden input per language, `field[en]`, `field[no]`. A plain string, as
  older data or params may hold, goes as one input.
  """
  def hidden_i18n(%{field: %{value: value}} = assigns) when is_map(value) do
    assigns = assign(assigns, :entries, Enum.sort(value))

    ~H"""
    <input :for={{language, text} <- @entries} type="hidden" name={"#{@field.name}[#{language}]"} value={text} />
    """
  end

  def hidden_i18n(assigns) do
    ~H"""
    <input type="hidden" name={@field.name} value={@field.value} />
    """
  end

  attr :field, FormField, required: true
  attr :value, :any
  attr :id_prefix, :string, default: nil

  def hidden(%{value: _value} = assigns) do
    ~H"""
    <.input type={:hidden} field={@field} value={@value} id_prefix={@id_prefix} />
    """
  end

  def hidden(assigns) do
    ~H"""
    <.input type={:hidden} field={@field} id_prefix={@id_prefix} />
    """
  end

  attr :id, :any, default: nil
  attr :name, :any, default: nil
  attr :type, :atom, default: :text
  attr :value, :any
  attr :disabled, :boolean
  attr :label, :string
  attr :uid, :string
  attr :id_prefix, :string
  attr :publish, :boolean, default: false

  attr :rest, :global,
    include:
      ~w(class placeholder phx-hook phx-debounce rows phx-update data-slug-for data-slug-type data-slug-prefix data-autosize autocomplete autocorrect spellcheck readonly form)

  attr :field, FormField, default: nil, doc: "a form field struct retrieved from the form, for example: @form[:email]"

  attr :hidden_input, :boolean, default: true
  attr :sync_insert, :boolean, default: false, doc: "`:string_list` only: send an inserted row at once"

  def input(%{type: :checkbox} = assigns) do
    assigns =
      assigns
      |> assign_new(:value, fn -> nil end)
      |> assign_new(:checked_value, fn -> "true" end)
      |> assign_new(:unchecked_value, fn -> "false" end)
      |> process_input_id()
      |> assign_a11y()

    assigns =
      assign(
        assigns,
        :checked,
        Phoenix.HTML.Form.normalize_value("checkbox", assigns.field.value)
      )

    if assigns.hidden_input do
      ~H"""
      <input type={:hidden} name={@field.name} id={"#{@id}-unchecked"} value={@unchecked_value} {@rest} />
      <input
        type={@type}
        name={@field.name}
        id={"#{@id}"}
        value={@checked_value}
        checked={@checked}
        aria-invalid={@aria_invalid}
        aria-describedby={@aria_describedby}
        aria-required={@aria_required}
        {@rest}
      />
      """
    else
      ~H"""
      <input
        type={@type}
        name={@field.name}
        id={"#{@id}"}
        value={@checked_value}
        aria-invalid={@aria_invalid}
        aria-describedby={@aria_describedby}
        aria-required={@aria_required}
        {@rest}
      />
      """
    end
  end

  # A repeatable list of short strings. Stateless on purpose: every value is a
  # text input named `field[]`, and the last row is always empty so typing in
  # it adds an entry on the next validate. Row ids are positional, so the row
  # that was the empty one keeps its id (and focus) when it becomes a value.
  #
  # The rows are drawn as the form last sent them, blank ones included, while
  # those are the field's value but for the blanks: LiveView keeps the focused
  # input's own value and patches the rest by id, so a list without the row
  # being cleared would shift the rows below it up into the wrong inputs. The
  # type drops blanks on cast, so the saved list has none.
  #
  # Drawn like an inline subform's table: one frame, a line per value, a
  # ghost × on hover and an insert button on the line above each row. The
  # `Brando.StringList` hook inserts and removes rows in the DOM, so the next
  # change sends the list in its new order.
  #
  # `sync_insert: true` makes an inserted row send the form's change at once.
  # Only for a form whose view keeps the blank row in its params and renders
  # it back: a form rebuilt from its data (a transformer entry, an
  # `inputs_for` row) has no blank row to render, so the inputs below the
  # insert would take the values above them.
  def input(%{type: :string_list} = assigns) do
    values = string_list_rows(assigns.field)

    assigns =
      assigns
      |> assign(:id, assigns.id || assigns.field.id)
      |> assign(:name, assigns.name || assigns.field.name)
      |> assign(:values, values ++ [""])
      |> assign(:last, length(values))
      |> assign(:row_label, string_list_label(assigns))
      |> process_input_id()
      |> assign_a11y()

    ~H"""
    <div
      class="string-list"
      id={@id}
      phx-hook="Brando.StringList"
      data-sync-insert={@sync_insert}
      aria-describedby={@aria_describedby}
    >
      <div
        :for={{value, index} <- Enum.with_index(@values)}
        class={["string-list-row", index == @last && "string-list-add"]}
      >
        <span class="string-list-gutter" aria-hidden="true">
          <span :if={index < @last}>{index + 1}</span>
          <.icon :if={index == @last} name="plus" />
        </span>
        <button
          :if={index < @last}
          type="button"
          class="string-list-insert"
          aria-label={gettext("Insert row")}
        >
          <.icon name="plus" />
        </button>
        <input
          type="text"
          name={"#{@name}[]"}
          id={"#{@id}_#{index}"}
          value={value}
          class="text string-list-input"
          placeholder={index == @last && gettext("Add another…")}
          phx-debounce={Map.get(@rest, :"phx-debounce", BrandoAdmin.Utils.input_debounce())}
          aria-invalid={@aria_invalid}
          aria-label={gettext("%{label}, row %{row}", label: @row_label, row: index + 1)}
        />
        <button
          :if={index < @last}
          type="button"
          class="string-list-remove"
          aria-label={gettext("Remove row")}
        >
          <.icon name="x" />
        </button>
      </div>
    </div>
    """
  end

  def input(%{type: :textarea} = assigns) do
    assigns =
      if assigns[:value] do
        assigns
      else
        assign(
          assigns,
          :value,
          Phoenix.HTML.Form.normalize_value("textarea", assigns.field.value)
        )
      end

    assigns =
      assigns
      |> assign(:id, assigns.id || assigns.field.id)
      |> assign(:name, assigns.name || assigns.field.name)
      |> process_input_id()
      |> assign_a11y()

    ~H"""
    <textarea
      type={@type}
      name={@name}
      id={@id}
      data-entry-observed={observation(@field)}
      aria-invalid={@aria_invalid}
      aria-describedby={@aria_describedby}
      aria-required={@aria_required}
      {@rest}
    ><%= @value %></textarea>
    """
  end

  def input(assigns) do
    assigns =
      assign_new(
        assigns,
        :value,
        fn -> maybe_html_escape(assigns.field.value) end
      )

    assigns =
      assigns
      |> assign(:id, assigns.id || assigns.field.id)
      |> assign(:name, assigns.name || assigns.field.name)
      |> assign(:hook, (assigns.publish && "Brando.PublishInput") || nil)
      |> assign(:published, assigns.publish and form_has?(assigns.value, assigns.field))
      |> process_input_id()
      |> assign_a11y()

    ~H"""
    <input
      type={@type}
      name={@name}
      id={@id}
      value={@value}
      data-entry-observed={observation(@field)}
      phx-hook={@hook}
      data-published={@published}
      aria-invalid={@aria_invalid}
      aria-describedby={@aria_describedby}
      aria-required={@aria_required}
      {@rest}
    />
    """
  end

  # Whether a published input shows what its form has. Another value is one its
  # component was given, which the form is to be told of
  # (assets/src/hooks/PublishInput).
  defp form_has?(value, %FormField{value: held}), do: value == held or input_text(value) == input_text(held)
  defp form_has?(_, _), do: false

  defp input_text(value) when is_binary(value) or is_atom(value) or is_number(value), do: to_string(value)
  defp input_text(value), do: value

  # LiveView can retain the control's displayed value while patching
  # the rest of the form, including the corresponding hidden input.
  defp observation(%FormField{form: %{options: opts}, field: key}), do: opts[:entry_observed][key]
  defp observation(_), do: nil

  # Every control the admin renders passes through `input/1`, so the accessible
  # state of a field is decided here rather than in the ~20 wrapper components.
  #
  # `Primitives.field_base/1` renders the instructions container as
  # `"<field id>-instructions"` and the message container as
  # `"<field id>-error"`, and both derive that id from the field the same way
  # (`process_input_id/1` mirrors `Primitives.field_id/1`), so the references
  # are always to elements that exist. It points at both unconditionally: each
  # container is rendered whether or not it currently holds anything, and an
  # empty one contributes nothing to the accessible description. Instructions
  # come first — a screen reader should read what the field wants before what
  # went wrong with it.
  #
  # A hidden input has no accessible presence to annotate, so it is skipped —
  # marking it invalid would announce a field the user cannot see or reach.
  defp assign_a11y(%{type: :hidden} = assigns) do
    assigns
    |> assign(:aria_invalid, nil)
    |> assign(:aria_describedby, nil)
    |> assign(:aria_required, nil)
  end

  defp assign_a11y(assigns) do
    field = assigns.field

    assigns
    |> assign(:aria_invalid, (field_invalid?(field) && "true") || nil)
    |> assign(:aria_describedby, "#{assigns.id}-instructions #{assigns.id}-error")
    |> assign(:aria_required, (field_required?(field) && "true") || nil)
  end

  # Gated on `used_input?/1` exactly as `Primitives.error_tag/1` is. Reading
  # `field.errors` alone marks every required field invalid the moment a blank
  # create form renders — a screen reader would read a form full of errors
  # before the user has typed anything, and there is no message to go with it.
  defp field_invalid?(%FormField{} = field), do: Phoenix.Component.used_input?(field) and field.errors != []
  defp field_invalid?(_), do: false

  defp field_required?(%FormField{form: %{source: %Ecto.Changeset{data: %schema{}}}, field: name}) do
    function_exported?(schema, :__required_attrs__, 0) and name in schema.__required_attrs__()
  end

  defp field_required?(_), do: false

  defp process_input_id(%{uid: nil, id_prefix: _id_prefix} = assigns), do: assign(assigns, :id, assigns.field.id)

  defp process_input_id(%{uid: uid, id_prefix: id_prefix} = assigns),
    do: assign(assigns, :id, "f-#{uid}-#{id_prefix}-#{assigns.field.id}")

  defp process_input_id(%{id: nil} = assigns), do: assign(assigns, :id, assigns.field.id)
  defp process_input_id(%{id: ""} = assigns), do: assign(assigns, :id, assigns.field.id)

  defp process_input_id(%{id: id, id_prefix: id_prefix} = assigns), do: assign(assigns, :id, "f-#{id_prefix}-#{id}")

  defp process_input_id(%{id: id} = assigns), do: assign(assigns, :id, id)
  defp process_input_id(assigns), do: assign(assigns, :id, assigns.field.id)

  defp maybe_html_escape(nil), do: nil
  defp maybe_html_escape(true), do: "true"
  defp maybe_html_escape(false), do: "false"
  defp maybe_html_escape(value), do: value

  @doc "The generated prefix and URL the slug shows for this form, including changes to other fields."
  def slug_preview(field, opts) do
    prefix = slug_prefix(opts[:prefix], field)

    url =
      if opts[:show_url] == true do
        entry = Ecto.Changeset.apply_changes(field.form.source)
        entry.__struct__.__absolute_url__(entry)
      end

    {prefix, url}
  end

  # `prefix:` goes in front of a generated slug, e.g. a parent page's URI.
  defp slug_prefix(prefix, %{form: %{source: %Ecto.Changeset{} = changeset}}) when is_function(prefix, 1),
    do: prefix.(changeset)

  defp slug_prefix(prefix, _field) when is_binary(prefix), do: prefix
  defp slug_prefix(_prefix, _field), do: nil

  defp prepare_slug_for(%{form: form}, slug_for) when is_list(slug_for) do
    slug_for
    |> Enum.reduce([], fn sf, acc -> acc ++ List.wrap("#{form.name}[#{sf}]") end)
    |> Enum.join(",")
  end

  defp prepare_slug_for(_form, nil), do: false
  defp prepare_slug_for(%{form: form}, slug_for), do: "#{form.name}[#{slug_for}]"

  # No radio is posted while none is chosen, so the field would never count
  # as used (`used_input?/1`) and its error after a failed save would not
  # show. The form's value is posted in its place, empty while none is
  # chosen: LiveView marks it unused until the form is submitted, as it does
  # other inputs, and the field's error then shows where other fields' do
  # until one is chosen. A checked radio comes after it and wins.
  #
  # It is the form's value and not always empty, so a row posts the choice
  # it has even while none of its radios is checked in the browser: Sortable's
  # copy of a dragged row took the check from the row that moved
  # (`assets/src/hooks/shared/sortableFallback.js`), and an empty value made
  # a reordered menu's save fail. The value is sent as text, as the radios'
  # are: a `false` attribute would leave the value out.
  attr :field, FormField, required: true

  defp posted_choice(assigns) do
    ~H"""
    <input type="hidden" name={@field.name} value={@field.value != nil && to_string(@field.value)} />
    """
  end

  # The error and instructions containers are `Primitives.field_base/1`'s,
  # which radios/1, status/1 and status_compact/1 render with the field's own
  # id.
  defp assign_choice_a11y(assigns) do
    field = assigns.field

    assigns
    |> assign(:aria_invalid, (field_invalid?(field) && "true") || nil)
    |> assign(:aria_describedby, "#{field.id}-instructions #{field.id}-error")
  end

  def status(assigns) do
    assigns =
      assigns
      |> prepare_input_component()
      |> assign_new(:id, fn -> nil end)
      |> assign_new(:statuses, fn ->
        [
          %{value: "draft", label: gettext("Draft")},
          %{value: "pending", label: gettext("Pending")},
          %{value: "published", label: gettext("Published")},
          %{value: "disabled", label: gettext("Deactivated")}
        ]
      end)
      |> assign_choice_a11y()

    if assigns.compact do
      status_compact(assigns)
    else
      ~H"""
      <Primitives.field_base
        field={@field}
        label={@label}
        instructions={@instructions}
        class={@class}
        compact={@compact}
        locked={@locked}
      >
        <:value>{option_text(@field, @statuses)}</:value>
        <.posted_choice field={@field} />
        <div
          class="radios-wrapper status"
          role="radiogroup"
          aria-label={@label || gettext("Status")}
          aria-invalid={@aria_invalid}
          aria-describedby={@aria_describedby}
        >
          <div :for={status <- @statuses} :key={status.value} class="form-check">
            <label class="form-check-label">
              <input
                type="radio"
                id={(@id || @field.id) <> "-#{status.value}"}
                name={@field.name}
                class="form-check-input"
                value={status.value}
                checked={status.value == to_string(@field.value)}
              />
              <span class={["label-text", "status-label", status.value]}>
                <svg class="status-dot" xmlns="http://www.w3.org/2000/svg" width="12" height="12" viewBox="0 0 12 12">
                  <circle class={status.value} r="6" cy="6" cx="6" />
                </svg>
                {status.label}
              </span>
            </label>
          </div>
        </div>
      </Primitives.field_base>
      """
    end
  end

  def status_compact(assigns) do
    assigns =
      assigns
      |> prepare_input_component()
      |> assign_choice_a11y()
      |> assign(:current_status, assigns.field.value)
      |> assign(
        :id,
        "status-dropdown-#{assigns.field.id}"
      )

    # The dot alone doesn't say which status it is
    current_label =
      Enum.find_value(assigns.statuses, fn status -> status.value == to_string(assigns.field.value) && status.label end)

    assigns = assign(assigns, :current_label, current_label)

    hide = hide_dropdown("##{assigns.id}") |> JS.set_attribute({"aria-expanded", "false"}, to: "##{assigns.id}-trigger")
    assigns = assign(assigns, :hide, hide)

    ~H"""
    <Primitives.field_base
      field={@field}
      label={@label}
      instructions={@instructions}
      class={@class}
      compact={@compact}
      locked={@locked}
      fit_content
    >
      <:value>{@current_label || value_text(nil)}</:value>
      <div
        class="radios-wrapper status compact"
        phx-click={
          toggle_dropdown("##{@id}") |> JS.toggle_attribute({"aria-expanded", "true", "false"}, to: "##{@id}-trigger")
        }
        phx-click-away={@hide}
      >
        <.posted_choice field={@field} />
        <button
          id={"#{@id}-trigger"}
          class="status-trigger"
          type="button"
          aria-label={"#{@label || gettext("Status")}: #{@current_label}"}
          aria-invalid={@aria_invalid}
          aria-describedby={@aria_describedby}
          data-tooltip={@current_label}
          aria-controls={@id}
          aria-expanded="false"
          phx-keydown={@hide |> JS.focus(to: "##{@id}-trigger")}
          phx-key="Escape"
        >
          <.status_circle status={@current_status} publish_at={nil} />
        </button>
        <div class="status-dropdown hidden" id={@id}>
          <%= for status <- @statuses do %>
            <div class="form-check">
              <label class="form-check-label">
                <input
                  type="radio"
                  id={(@id || @field.id) <> "-#{status.value}"}
                  name={@field.name}
                  class="form-check-input"
                  value={status.value}
                  checked={status.value == to_string(@field.value)}
                  phx-keydown={@hide |> JS.focus(to: "##{@id}-trigger")}
                  phx-key="Escape"
                />
                <span class={["label-text", "status-label", status.value]}>
                  <svg class="status-dot" xmlns="http://www.w3.org/2000/svg" width="12" height="12" viewBox="0 0 12 12">
                    <circle class={status.value} r="6" cy="6" cx="6" />
                  </svg>
                  {status.label}
                </span>
              </label>
            </div>
          <% end %>
        </div>
      </div>
    </Primitives.field_base>
    """
  end

  attr :field, FormField
  attr :label, :string
  attr :instructions, :string
  attr :class, :string
  attr :compact, :boolean
  attr :placeholder, :string
  attr :disabled, :boolean
  attr :debounce, :integer
  attr :monospace, :boolean
  attr :change, :any, default: nil
  attr :target, :any, default: nil
  attr :opts, :list, default: []

  def i18n_text(assigns) do
    assigns
    |> prepare_input_component()
    |> assign_new(:opts, fn -> [] end)
    |> assign(:kind, :text)
    |> i18n_field()
  end

  defp string_list_rows(%FormField{} = field) do
    {:ok, values} = Brando.Type.StringList.cast(field.value)
    sent = sent_rows(field)

    if is_list(sent) and Brando.Type.StringList.normalize(sent) == values,
      do: sent |> Enum.map(&to_string/1) |> drop_trailing_blanks(),
      else: values
  end

  defp sent_rows(%FormField{form: %Phoenix.HTML.Form{params: params}, field: name, value: value}) do
    case params do
      %{} -> Map.get(params, to_string(name), value)
      _none -> value
    end
  end

  # Each row's aria-label ends with its number, which the `Brando.StringList`
  # hook rewrites when rows are inserted or removed.
  defp string_list_label(%{label: label}) when label not in [nil, :hidden], do: Options.label_text(label)
  defp string_list_label(%{field: field}), do: field.field |> to_string() |> Brando.Utils.humanize()

  defp drop_trailing_blanks(rows),
    do: rows |> Enum.reverse() |> Enum.drop_while(&(String.trim(&1) == "")) |> Enum.reverse()

  attr :field, FormField
  attr :label, :string
  attr :instructions, :string
  attr :class, :string
  attr :compact, :boolean
  attr :opts, :list
  attr :sync_insert, :boolean, default: false

  @doc """
  A repeatable list of short strings, as a blueprint form input.

      input :alternate_names, :string_list, label: t("Alternate names")

  Wraps the stateless `:string_list` control (see `input/1`) in the standard
  field chrome. The attribute should use `Brando.Type.StringList`.
  """
  def string_list(assigns) do
    assigns = prepare_input_component(assigns)

    ~H"""
    <Primitives.field_base
      field={@field}
      label={@label}
      instructions={@instructions}
      class={@class}
      compact={@compact}
      locked={@locked}
    >
      <:value>{@field.value |> Brando.Type.StringList.cast() |> elem(1) |> value_text()}</:value>
      <.input type={:string_list} field={@field} label={@label} sync_insert={@sync_insert} phx-debounce={@debounce} />
    </Primitives.field_base>
    """
  end

  attr :field, FormField
  attr :label, :string
  attr :instructions, :string
  attr :class, :string
  attr :compact, :boolean
  attr :placeholder, :string
  attr :disabled, :boolean
  attr :readonly, :boolean, default: nil
  attr :debounce, :integer
  attr :monospace, :boolean
  attr :change, :any, default: nil
  attr :target, :any, default: nil
  attr :opts, :list

  @doc """
  A text field for a setting most editors leave alone, such as a menu item's
  key: it reads "Key: projects" and opens into a field when clicked. The
  input is always in the form, so its value is always posted.
  """
  def disclosed_text(assigns) do
    assigns = prepare_input_component(assigns)
    wrapper = "#{assigns.field.id}-disclosure"
    assigns = assign(assigns, :wrapper, wrapper)

    ~H"""
    <div id={@wrapper} class="disclosed-text" data-open={@field.errors != []}>
      <%!-- An attribute, not a class: JS.add_class applies in a later frame,
      so the focus would find the field still hidden. --%>
      <button
        type="button"
        class="disclosed-text-summary"
        disabled={@locked}
        phx-click={
          JS.set_attribute({"data-open", ""}, to: "##{@wrapper}")
          |> JS.focus(to: "##{@field.id}")
        }
      >
        {@label}: <code>{@field.value}</code> <.icon name={if @locked, do: "lock", else: "square-pen"} />
      </button>
      <div class="disclosed-text-field">
        <Primitives.field_base
          field={@field}
          label={@label}
          instructions={@instructions}
          class={@class}
          compact={@compact}
          locked={@locked && :readonly}
        >
          <.input
            type={:text}
            field={@field}
            placeholder={@placeholder}
            class={["text", @monospace && "monospace"]}
            readonly={@locked}
            phx-debounce={@debounce}
          />
        </Primitives.field_base>
      </div>
    </div>
    """
  end

  attr :field, FormField
  attr :label, :string
  attr :instructions, :string
  attr :class, :string
  attr :compact, :boolean
  attr :placeholder, :string
  attr :disabled, :boolean
  attr :readonly, :boolean, default: nil
  attr :debounce, :integer
  attr :monospace, :boolean
  attr :change, :any, default: nil
  attr :target, :any, default: nil
  attr :opts, :list
  attr :ai_actions, :list, default: [], doc: "the field's AI actions, from `Brando.AI.FieldAction.for_field/3`"
  attr :ai_panel, :string, default: nil, doc: "the suggestion panel's id, `FieldActions.id/2`"
  attr :form_id, :string, default: nil, doc: "the entry form's id, which runs and accepts AI actions"
  attr :current_user, :any, default: nil

  def text(assigns) do
    assigns =
      assigns
      |> prepare_input_component()
      |> prepare_ai_support()

    ~H"""
    <Primitives.field_base
      field={@field}
      label={@label}
      instructions={@instructions}
      class={@class}
      compact={@compact}
      locked={@locked && :readonly}
    >
      <:header :if={@field_actions != []}>
        <FieldActions.menu field={@field} actions={@field_actions} target={@target} panel={@ai_panel} />
      </:header>
      <div class="input-with-action">
        <.input
          type={:text}
          field={@field}
          placeholder={@placeholder}
          readonly={@locked}
          class={["text", @monospace && "monospace"]}
          phx-debounce={@debounce}
          data-watch-focus
          phx-target={@target}
          phx-change={@change}
        />
      </div>
      <.live_component
        :if={@field_actions != []}
        module={FieldActions}
        id={@ai_panel}
        field={@field}
        type={:text}
        form_target={@target}
        form_id={@form_id}
      />
    </Primitives.field_base>
    """
  end

  attr :field, FormField
  attr :label, :string, default: nil
  attr :default_value, :string, default: nil
  attr :target, :any, default: nil
  attr :opts, :list, default: []

  def override_text(assigns) do
    assigns = prepare_input_component(assigns)

    is_overridden =
      assigns.field.value not in [nil, ""]

    assigns =
      assigns
      |> assign(:is_overridden, is_overridden)
      |> assign(:display_placeholder, assigns.default_value || "")

    ~H"""
    <Primitives.field_base
      field={@field}
      label={@label}
      instructions={@instructions}
      class={@class}
      compact={@compact}
      locked={@locked && :readonly}
    >
      <div class="input-with-action has-action">
        <.input
          type={:text}
          field={@field}
          placeholder={@display_placeholder}
          class={["text", @is_overridden && "is-overridden"]}
          readonly={@locked}
          phx-debounce={@debounce}
          data-watch-focus
        />
        <button
          :if={@is_overridden && !@locked}
          type="button"
          class="override-reset-button"
          phx-click={
            Phoenix.LiveView.JS.set_attribute({"value", ""}, to: "##{@field.id}")
            |> Phoenix.LiveView.JS.dispatch("input", to: "##{@field.id}")
          }
          aria-label={gettext("Reset to default")}
          data-tooltip={gettext("Reset to default")}
        >
          <.icon name="undo-2" />
        </button>
      </div>
    </Primitives.field_base>
    """
  end

  attr :label, :string, default: nil
  attr :fields, :list
  attr :target, :any, default: nil

  def override_toggle_group(assigns) do
    # `field.value` is a boolean straight from the changeset, but a *string*
    # once the block form has round-tripped through params — the hidden input
    # below submits "true"/"false". Comparing it strictly against `true` drew
    # every toggle as off no matter what the ref held, so a block that inherited
    # `autoplay: true` from its module template looked completely switched off.
    # Worse, `toggle_override` reads the changeset's real boolean and writes
    # `!value`, so the first click on a toggle that *looked* off turned the
    # setting off for real. The inline reset arrow appeared on fields that were
    # not overridden for the same reason ("false" != false), and one click on it
    # replaced a module template's value with nil. Normalize before comparing.
    rows =
      Enum.map(assigns.fields, fn {field, label, default_val} ->
        {field, label, default_val, override_value(field.value)}
      end)

    any_overridden =
      Enum.any?(rows, fn {_field, _label, default_val, value} ->
        value != nil and value != (default_val || false)
      end)

    assigns =
      assigns
      |> assign(:rows, rows)
      |> assign(:any_overridden, any_overridden)

    ~H"""
    <fieldset class="override-toggle-group">
      <legend>
        {@label}
        <button
          :if={@any_overridden}
          type="button"
          class="override-reset-all"
          aria-label={gettext("Reset all to defaults")}
          phx-click="reset_override_group"
          phx-target={@target}
          phx-value-fields={Enum.map_join(@rows, ",", fn {f, _, _, _} -> f.field end)}
        >
          <.icon name="undo-2" />
        </button>
      </legend>
      <div :for={{field, label, default_val, value} <- @rows} class="override-toggle-row">
        <input :if={value != nil} type="hidden" name={field.name} value={to_string(value)} />
        <button
          type="button"
          class={[
            "override-toggle-btn",
            (value == true || (value == nil && default_val)) && "active"
          ]}
          role="switch"
          aria-label={label}
          aria-checked={to_string(value == true || (value == nil && default_val) || false)}
          phx-click="toggle_override"
          phx-target={@target}
          phx-value-field={to_string(field.field)}
          phx-value-default={to_string(default_val || false)}
        ></button>
        <span class="override-toggle-label">{label}</span>
        <button
          :if={value != nil && value != (default_val || false)}
          type="button"
          class="override-reset-inline"
          aria-label={gettext("Reset %{label} to default", label: label)}
          phx-click="reset_override"
          phx-target={@target}
          phx-value-field={field.field}
        >
          <.icon name="undo-2" />
        </button>
      </div>
    </fieldset>
    """
  end

  defp override_value(value) when value in [true, "true"], do: true
  defp override_value(value) when value in [false, "false"], do: false
  defp override_value(_value), do: nil

  attr :field, FormField
  attr :label, :string
  attr :instructions, :string
  attr :placeholder, :string
  attr :target, :any, default: nil
  attr :opts, :list
  attr :ai_actions, :list, default: [], doc: "the field's AI actions, from `Brando.AI.FieldAction.for_field/3`"
  attr :ai_panel, :string, default: nil, doc: "the suggestion panel's id, `FieldActions.id/2`"
  attr :form_id, :string, default: nil, doc: "the entry form's id, which runs and accepts AI actions"
  attr :current_user, :any, default: nil

  def textarea(assigns) do
    assigns =
      assigns
      |> prepare_input_component()
      |> prepare_ai_support()

    assigns =
      assigns
      |> assign(:rows, assigns.opts[:rows] || 3)
      |> assign(:generated_uid, make_uid(assigns.field, assigns.uid))
      |> assign(:monospace, assigns.opts[:monospace])

    ~H"""
    <Primitives.field_base
      field={@field}
      label={@label}
      instructions={@instructions}
      class={@class}
      compact={@compact}
      locked={@locked && :readonly}
    >
      <:header :if={@field_actions != []}>
        <FieldActions.menu field={@field} actions={@field_actions} target={@target} panel={@ai_panel} />
      </:header>
      <div class="input-with-action">
        <.input
          type={:textarea}
          field={@field}
          class={["text", @monospace && "monospace"]}
          placeholder={@placeholder}
          rows={@rows}
          readonly={@locked}
          phx-debounce={@debounce}
          phx-target={@target}
          data-watch-focus
          id={@generated_uid}
        />
      </div>
      <.live_component
        :if={@field_actions != []}
        module={FieldActions}
        id={@ai_panel}
        field={@field}
        type={:textarea}
        form_target={@target}
        form_id={@form_id}
      />
    </Primitives.field_base>
    """
  end

  # The field's AI actions (`ai_actions:`, the deprecated `ai:` and a meta
  # field's site prompt; see `Brando.AI.FieldAction.for_field/3`). Each
  # result is a suggestion under the field; nothing writes the field.
  defp prepare_ai_support(assigns) do
    assigns
    |> assign(:field_actions, FieldActions.available(assigns))
    |> assign(:ai_panel, assigns[:ai_panel] || FieldActions.id(assigns.field))
  end

  # Write with AI in a rich text toolbar: in a top-level input of an entry
  # form (the form answers its requests) that asks for it with
  # `write_with_ai:`, when AI is configured for its model.
  defp assign_write_with_ai(assigns) do
    write_with_ai? =
      !is_nil(assigns[:target]) && !is_nil(assigns[:form_id]) &&
        RichTextAI.enabled?(RichTextAI.input_config(assigns.opts || []))

    assign(assigns, :write_with_ai?, write_with_ai?)
  end

  attr :field, FormField
  attr :label, :string
  attr :instructions, :string
  attr :class, :string
  attr :compact, :boolean
  attr :placeholder, :string
  attr :disabled, :boolean
  attr :debounce, :integer
  attr :monospace, :boolean
  attr :change, :any, default: nil
  attr :target, :any, default: nil
  attr :opts, :list, default: []

  def i18n_textarea(assigns) do
    assigns
    |> prepare_input_component()
    |> assign_new(:opts, fn -> [] end)
    |> assign(:kind, :textarea)
    |> i18n_field()
  end

  @doc """
  The languages an i18n input offers: `:admin` (the admin interface's, the
  default — what module names use) or `:content` (the site's content
  languages — what image text uses).
  """
  @spec i18n_languages(:admin | :content) :: [{String.t(), String.t()}]
  def i18n_languages(source \\ :admin) do
    languages = if source == :content, do: Brando.Languages.languages(), else: Brando.config(:admin_languages)

    languages
    |> List.wrap()
    |> Enum.map(fn language -> {to_string(language[:value]), language[:text] || to_string(language[:value])} end)
  end

  # A blueprint label may arrive HTML-safe ({:safe, iodata}); an attribute
  # built by interpolation needs its text.
  defp label_text({:safe, _} = label), do: Phoenix.HTML.safe_to_string(label)
  defp label_text(label), do: to_string(label)

  # One tab per language over a single input area. Which tab is open lives
  # in the browser (JS class commands, which survive patches); every
  # language's input is always in the form, so all of them submit.
  defp suggest_event(true), do: "suggest_entry_alt_text"
  defp suggest_event(event) when is_binary(event), do: event
  defp suggest_event(_), do: nil

  # change/2 and legacy values can carry an uncast string. Preserve it in
  # the default language so submitting another field cannot erase it.
  defp i18n_value(value) do
    case I18nString.cast(value) do
      {:ok, value} -> value
      :error -> %{}
    end
  end

  # Validation params include LiveView's unused-field markers. They are
  # form metadata, not translations to preserve as hidden controls.
  defp unlisted_translations(value, languages) do
    value
    |> Map.drop(Enum.map(languages, &elem(&1, 0)))
    |> Map.reject(fn
      {"_unused_" <> _, _} -> true
      _ -> false
    end)
  end

  defp i18n_field(assigns) do
    opts = assigns.opts || []
    languages = i18n_languages(Keyword.get(opts, :languages, :admin))
    value = i18n_value(assigns.field.value)
    unlisted_translations = unlisted_translations(value, languages)

    assigns =
      assigns
      |> assign(:languages, languages)
      |> assign(:value, value)
      |> assign(:unlisted_translations, unlisted_translations)
      |> assign(:rows, opts[:rows] || 3)
      |> assign(:i18n_id, "#{assigns.field.id}-i18n")
      # `suggest_alt: true` on an image form's alt field, or the event name
      # (and `suggest_target`) where another component owns the image
      |> assign(:suggest_event, suggest_event(opts[:suggest_alt]))
      |> assign(:suggest_target, opts[:suggest_target] || assigns[:target])
      # The suggestion panel of this image's alt field: another image's
      # field (the drawer moving on) has another, empty one
      |> assign(
        :alt_suggestion_id,
        AltTextSuggestion.id(assigns.field.id, Brando.Utils.try_path(assigns.field, [:form, :source, :data, :id]))
      )
      |> then(fn assigns ->
        assign(
          assigns,
          :suggest_alt?,
          !is_nil(assigns.suggest_event) && !is_nil(assigns.suggest_target) &&
            Brando.AI.configured?(Brando.Images.AltText.ai_opts())
        )
      end)
      |> assign(:first, languages |> List.first() |> then(&(&1 && elem(&1, 0))))
      # One language has nothing to switch to: no tabs, just the input.
      |> assign(:tabs?, match?([_, _ | _], languages))
      # The label the field shows (`Primitives.field_base/1`): without one
      # from the Blueprint, the field's name
      |> assign(:label_text, label_text(assigns[:label] || Brando.Utils.humanize(to_string(assigns.field.field))))
      # A language is only missing once another has text; an empty field is
      # just empty, not missing a translation in every language.
      |> assign(:written?, Enum.any?(languages, fn {language, _} -> !blank_i18n?(value[language]) end))

    ~H"""
    <Primitives.field_base
      field={@field}
      label={@label}
      instructions={@instructions}
      class={@class}
      compact={@compact}
      locked={@locked && :readonly}
    >
      <div class={["i18n-field", "i18n-#{@kind}"]} id={@i18n_id}>
        <%!-- Removing a configured language hides its tab, not its stored text. --%>
        <input
          :for={{language, text} <- @unlisted_translations}
          type="hidden"
          name={"#{@field.name}[#{language}]"}
          value={text}
        />
        <div :if={@tabs? || (@suggest_alt? && !@locked)} class="i18n-head">
          <div :if={@tabs?} class="i18n-tabs" role="tablist" aria-label={@label}>
            <button
              :for={{language, name} <- @languages}
              type="button"
              role="tab"
              id={"#{@i18n_id}-tab-#{language}"}
              class={["i18n-tab", language == @first && "is-active"]}
              aria-selected={to_string(language == @first)}
              aria-controls={"#{@i18n_id}-panel-#{language}"}
              title={name}
              data-missing={to_string(@written? and blank_i18n?(@value[language]))}
              phx-click={select_i18n_tab(@i18n_id, language)}
            >
              {language}
            </button>
          </div>
          <%!-- An image's alt text, described by AI: a suggestion under the
                field until it is accepted --%>
          <AIAction.button
            :if={@suggest_alt? && !@locked}
            size={:compact}
            class="i18n-suggest"
            phx-click={@suggest_event}
            phx-target={@suggest_target}
            phx-value-panel={@alt_suggestion_id}
          >
            {gettext("Suggest alt text")}
          </AIAction.button>
        </div>
        <div
          :for={{language, name} <- @languages}
          id={"#{@i18n_id}-panel-#{language}"}
          role={@tabs? && "tabpanel"}
          aria-labelledby={@tabs? && "#{@i18n_id}-tab-#{language}"}
          class={["i18n-panel", language == @first && "is-active"]}
        >
          <input
            :if={@kind == :text}
            type="text"
            id={"#{@field.id}_#{language}"}
            name={"#{@field.name}[#{language}]"}
            value={@value[language]}
            class="text"
            lang={language}
            aria-label={"#{@label_text} (#{name})"}
            readonly={@locked}
            phx-debounce={@debounce}
            phx-target={@target}
            data-watch-focus
          />
          <textarea
            :if={@kind == :textarea}
            id={"#{@field.id}_#{language}"}
            name={"#{@field.name}[#{language}]"}
            class="text"
            rows={@rows}
            lang={language}
            aria-label={"#{@label_text} (#{name})"}
            readonly={@locked}
            phx-debounce={@debounce}
            phx-target={@target}
            data-watch-focus
          >{@value[language]}</textarea>
        </div>
      </div>
      <.live_component
        :if={@suggest_alt?}
        module={AltTextSuggestion}
        id={@alt_suggestion_id}
        owner={@suggest_target}
        scope={@suggest_event}
        languages={@languages}
        retry_event={@suggest_event}
        retry_target={@suggest_target}
      />
    </Primitives.field_base>
    """
  end

  defp select_i18n_tab(id, language) do
    JS.remove_class("is-active", to: "##{id} .i18n-tab, ##{id} .i18n-panel")
    |> JS.set_attribute({"aria-selected", "false"}, to: "##{id} .i18n-tab")
    |> JS.add_class("is-active", to: "##{id}-tab-#{language}, ##{id}-panel-#{language}")
    |> JS.set_attribute({"aria-selected", "true"}, to: "##{id}-tab-#{language}")
  end

  defp blank_i18n?(value) when is_binary(value), do: String.trim(value) == ""
  defp blank_i18n?(_), do: true

  def toggle(assigns) do
    assigns =
      assigns
      |> prepare_input_component()
      |> assign_new(:inner_block, fn -> nil end)
      |> assign_new(:tiny, fn -> false end)

    ~H"""
    <%= if @tiny do %>
      <%!-- The inert switch hides its label and state from a screen reader --%>
      <span :if={@locked} class="visually-hidden">
        {@label}, {gettext("Locked")}, {checked_text(@field, :toggle)}
      </span>
      <div class="tiny-toggle-wrapper" data-locked={@locked && "true"} inert={@locked}>
        <Primitives.label field={@field} class="switch small" skip_presence>
          <%= if @inner_block do %>
            {render_slot(@inner_block)}
          <% else %>
            <.input type={:checkbox} field={@field} />
          <% end %>
          <div class="slider round"></div>
        </Primitives.label>
        <span class="tiny-toggle-label">{@label}</span>
      </div>
    <% else %>
      <Primitives.field_base
        field={@field}
        label={@label}
        instructions={@instructions}
        class={@class}
        compact={@compact}
        locked={@locked}
        left_justify_meta
      >
        <:value>{checked_text(@field, :toggle)}</:value>
        <Primitives.label field={@field} class={["switch", @compact && "small"]} skip_presence>
          <%= if @inner_block do %>
            {render_slot(@inner_block)}
          <% else %>
            <.input type={:checkbox} field={@field} />
          <% end %>
          <div class="slider round"></div>
        </Primitives.label>
      </Primitives.field_base>
    <% end %>
    """
  end
end
