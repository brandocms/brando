defmodule BrandoAdmin.Components.Form.InputTest do
  # Not async: sets the node's :default_language, which every test reads
  use ExUnit.Case, async: false

  import Brando.Test.Support, only: [put_test_env: 2]
  import Ecto.Changeset, only: [cast: 3, cast_embed: 2]
  import Phoenix.Component, only: [to_form: 2]
  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias BrandoAdmin.Components.Form.Input

  defmodule TestEntry do
    use Ecto.Schema

    embedded_schema do
      field :title, :string
      field :body, :string
      field :meta_description, :string
    end
  end

  defmodule TestRow do
    use Ecto.Schema

    @primary_key false
    embedded_schema do
      field :title, :string
      field :note, :string
    end

    def changeset(row, params), do: cast(row, params, [:title, :note])
  end

  defmodule TestHolder do
    use Ecto.Schema

    embedded_schema do
      embeds_one :one, TestRow
      embeds_many :many, TestRow
    end
  end

  defmodule TestStored do
    use Ecto.Schema

    schema "stored" do
      field :title, :string
    end
  end

  defmodule TestMarkets do
    use Ecto.Schema

    embedded_schema do
      field :area_served, Brando.Type.StringList, default: []
    end
  end

  defmodule TestI18n do
    use Ecto.Schema

    embedded_schema do
      field :position, :map
    end
  end

  test "entry fields use the typing delay unless the form supplies one" do
    entry = %TestEntry{} |> cast(%{}, [:title, :body]) |> to_form(as: :entry)
    markets = %TestMarkets{} |> cast(%{}, [:area_served]) |> to_form(as: :markets)

    for {kind, field} <- [
          text: entry[:title],
          textarea: entry[:body],
          slug: entry[:title],
          rich_text: entry[:body],
          string_list: markets[:area_served]
        ],
        {opts, expected} <- [{[], "120"}, {[debounce: 0], "0"}, {[debounce: 750], "750"}, {[debounce: "blur"], "blur"}] do
      html = render_component(Function.capture(Input, kind, 1), field: field, label: "Test", opts: opts)
      assert Floki.attribute(Floki.parse_document!(html), "[phx-debounce]", "phx-debounce") == [expected]
    end
  end

  test "the code editor keeps its own delay and accepts a site override" do
    form = %TestEntry{} |> cast(%{}, [:body]) |> to_form(as: :entry)

    for {opts, expected} <- [{[], "300"}, {[debounce: 750], "750"}] do
      html = render_component(&Input.code/1, field: form[:body], label: "Code", opts: opts)
      assert Floki.attribute(Floki.parse_document!(html), "textarea", "phx-debounce") == [expected]
    end
  end

  describe "i18n_text/1" do
    # Blueprint labels can arrive HTML-safe; interpolating one into an
    # aria-label crashed the whole form.
    test "renders with an HTML-safe label, its text in each tab's aria-label" do
      form = %TestI18n{} |> cast(%{"position" => %{"en" => "Designer"}}, [:position]) |> to_form(as: :employee)

      html = render_component(&Input.i18n_text/1, field: form[:position], label: {:safe, "Position"}, opts: [])

      assert html =~ ~s(value="Designer")
      assert html =~ ~r/aria-label="Position \(/
    end
  end

  for kind <- [:i18n_text, :i18n_textarea] do
    test "#{kind} preserves an uncast string in the default content language" do
      # New variable changesets use change/2, which leaves labels as strings.
      # The header reads them correctly; the editor must submit them too.
      put_test_env(:default_language, "no")

      form =
        %Brando.Content.Var{}
        |> Ecto.Changeset.change(label: "Label")
        |> to_form(as: :var)

      html = render_component(Function.capture(Input, unquote(kind), 1), field: form[:label], label: "Label", opts: [])
      doc = Floki.parse_document!(html)
      input = Floki.find(doc, ~s([name="var[label][no]"]))
      other_language_input = Floki.find(doc, ~s([name="var[label][en]"]))

      assert input != []
      assert other_language_input != []

      if unquote(kind) == :i18n_text do
        assert Floki.attribute(input, "value") == ["Label"]
        assert Floki.attribute(other_language_input, "value") in [[], [""]]
      else
        assert Floki.text(input) == "Label"
        assert Floki.text(other_language_input) == ""
      end
    end
  end

  describe "color/1" do
    # The browser sends the hidden input: what only the picker shows is lost
    # with the next patch
    test "sends the default it shows for an empty field" do
      for {params, color} <- [{%{}, "#ff0000"}, {%{"title" => "#00ff00"}, "#00ff00"}] do
        form = %TestEntry{} |> cast(params, [:title]) |> to_form(as: :entry)
        html = render_component(&Input.color/1, field: form[:title], label: "Color", opts: [default: "#ff0000"])
        doc = Floki.parse_document!(html)
        assert Floki.attribute(doc, "input[type=hidden]", "value") == [color]
        assert Floki.attribute(doc, "[data-color]", "data-color") == [color]
      end
    end

    test "leaves a field empty that was cleared" do
      form = %TestEntry{title: "#00ff00"} |> cast(%{"title" => ""}, [:title]) |> to_form(as: :entry)
      html = render_component(&Input.color/1, field: form[:title], label: "Color", opts: [default: "#ff0000"])
      doc = Floki.parse_document!(html)
      assert Floki.attribute(doc, "input[type=hidden]", "value") in [[], [""]]
      assert Floki.attribute(doc, "[phx-hook='Brando.ColorPicker']", "data-color") == []
    end
  end

  # What the input posts, which is what its picker shows. A date is text here.
  defp shown(c, form, opts \\ [])
  defp shown(c, %Ecto.Changeset{} = changeset, opts), do: shown(c, to_form(changeset, as: :entry), opts)

  defp shown(%{kind: kind, default: default}, form, opts) do
    opts = Keyword.merge([default: default], opts)
    html = render_component(Function.capture(Input, kind, 1), field: form[:title], label: "Field", opts: opts)
    doc = Floki.parse_document!(html)
    hook = Floki.attribute(doc, "[phx-hook]", if(kind == :color, do: "data-color", else: "data-value"))
    [value] = [Floki.attribute(doc, "input[type=hidden]", "value"), hook] |> Enum.map(&Enum.join/1) |> Enum.uniq()
    value
  end

  for {kind, default} <- [color: "#ff0000", date: "2026-12-01", datetime: "2026-12-01T12:00:00Z"] do
    describe "the default of a #{kind}" do
      @describetag kind: kind, default: default

      test "is for a new entry or row, until the field is cleared", c do
        for data <- [%TestEntry{}, %TestStored{}] do
          new = cast(data, %{}, [:title])
          assert shown(c, new) == c.default
          assert shown(c, new, default: fn -> c.default end) == c.default
          assert shown(c, cast(data, %{"title" => ""}, [:title])) == ""
        end
      end

      test "is not for one that is stored without a value", c do
        for data <- [%TestEntry{id: "row"}, Ecto.put_meta(%TestStored{id: 1}, state: :loaded)] do
          assert shown(c, cast(data, %{}, [:title])) == ""
          assert shown(c, cast(%{data | title: c.default}, %{"title" => ""}, [:title])) == ""
        end
      end

      # With the rows' forms as `inputs_for` makes them
      test "is for a new row without an id, and not for a stored one", c do
        rows = fn holder, params ->
          form = holder |> cast(params, []) |> cast_embed(:one) |> cast_embed(:many) |> to_form(as: :entry)
          for name <- [:one, :many], row <- Phoenix.HTML.FormData.to_form(form.source, form, name, []), do: shown(c, row)
        end

        stored = %TestHolder{one: %TestRow{note: "One"}, many: [%TestRow{note: "Two"}, %TestRow{title: c.default}]}
        posted = &%{"one" => &1, "many" => %{"0" => &1}}

        # A field for one row shows its inputs before it has one
        assert rows.(%TestHolder{}, %{}) == [c.default]
        assert rows.(%TestHolder{}, posted.(%{"note" => "New"})) == [c.default, c.default]
        assert rows.(%TestHolder{}, posted.(%{"title" => ""})) == ["", ""]
        assert rows.(stored, %{}) == ["", "", c.default]
      end

      # Nobody clears a locked input, and a save gives it its default (`LockedFields`)
      test "is for a stored one where the input is locked", c do
        assert shown(c, cast(%TestEntry{id: "row"}, %{}, [:title]), readonly: true) == c.default
      end
    end
  end

  describe "radios/1" do
    test "options may come from a function given the form, as a select's can" do
      form = %TestEntry{} |> cast(%{"title" => "m"}, [:title]) |> to_form(as: :entry)

      options = fn %Phoenix.HTML.Form{} = given, opts ->
        assert given.name == "entry"
        assert Keyword.has_key?(opts, :options)
        [%{label: "Small", value: "s"}, %{label: "Medium", value: "m"}]
      end

      html = render_component(&Input.radios/1, field: form[:title], label: "Size", opts: [options: options])

      assert html =~ "Small"
      assert html =~ ~r/value="m"[^>]*checked/
    end
  end

  describe "email/1" do
    test "tells the browser and password managers not to fill it" do
      form = %TestEntry{} |> cast(%{}, [:title]) |> to_form(as: :entry)

      html = render_component(&Input.email/1, field: form[:title], label: "Email", opts: [])

      assert html =~ ~s(type="email")
      assert html =~ ~s(autocomplete="off")
      assert html =~ "data-1p-ignore"
      assert html =~ ~s(data-lpignore="true")
      assert html =~ "data-bwignore"
    end
  end

  describe "checkbox/1" do
    test "has one presence slot, the field label's, so its id is unique" do
      form = %TestEntry{} |> cast(%{}, [:title]) |> to_form(as: :entry)

      html = render_component(&Input.checkbox/1, field: form[:title], label: "Confirmed", opts: [])

      assert length(Regex.scan(~r/id="entry_title-field-presence"/, html)) == 1
    end
  end

  describe "input/1 with type :string_list" do
    defp markets_form(params) do
      %TestMarkets{}
      |> cast(params, [:area_served])
      |> to_form(as: :config)
    end

    test "renders one text input per value plus a trailing empty one" do
      form = markets_form(%{"area_served" => ["Norway", "Europe"]})
      html = render_component(&Input.input/1, type: :string_list, field: form[:area_served])

      assert html =~ ~s(name="config[area_served][]")
      assert html =~ ~s(id="config_area_served_0")
      assert html =~ ~s(value="Norway")
      assert html =~ ~s(value="Europe")
      assert html =~ ~s(id="config_area_served_2")
      assert length(Regex.scan(~r/<input/, html)) == 3
    end

    test "a legacy comma string renders as rows" do
      form = markets_form(%{"area_served" => "Norway, Europe"})
      html = render_component(&Input.input/1, type: :string_list, field: form[:area_served])
      assert html =~ ~s(value="Norway")
      assert html =~ ~s(value="Europe")
    end

    # A cleared row stays a row while the form sends it, so the rows below it
    # keep their ids: the browser keeps the focused input's own value and
    # takes the others by id
    test "a row cleared in the form stays, blank, in its place" do
      form = markets_form(%{"area_served" => ["Norway", "", "Europe", ""]})
      html = render_component(&Input.input/1, type: :string_list, field: form[:area_served])

      assert html =~ ~s(id="config_area_served_1" value="")
      assert html =~ ~r/id="config_area_served_2" value="Europe"/
      assert length(Regex.scan(~r/<input/, html)) == 4
    end

    test "the field's own value wins over sent rows that are another list" do
      form =
        %TestMarkets{}
        |> cast(%{"area_served" => ["Norway", ""]}, [:area_served])
        |> Ecto.Changeset.put_change(:area_served, ["Europe"])
        |> to_form(as: :config)

      html = render_component(&Input.input/1, type: :string_list, field: form[:area_served])

      assert html =~ ~s(value="Europe")
      refute html =~ ~s(value="Norway")
      assert length(Regex.scan(~r/<input/, html)) == 2
    end

    # Only a form that renders its blank rows back may send an insert at once
    test "sends an inserted row at once only when asked" do
      form = markets_form(%{"area_served" => ["Norway"]})

      refute render_component(&Input.input/1, type: :string_list, field: form[:area_served]) =~ "data-sync-insert"

      assert render_component(&Input.input/1, type: :string_list, field: form[:area_served], sync_insert: true) =~
               "data-sync-insert"

      refute render_component(&Input.string_list/1, field: form[:area_served], label: "Area") =~ "data-sync-insert"

      assert render_component(&Input.string_list/1, field: form[:area_served], label: "Area", sync_insert: true) =~
               "data-sync-insert"
    end

    test "each row is named by the field's label and its row number" do
      form = markets_form(%{"area_served" => ["Norway"]})
      html = render_component(&Input.string_list/1, field: form[:area_served], label: {:safe, "Markets"})

      assert [_, _] = Regex.scan(~r/aria-label="Markets\b[^"]*\b[12]"/, html)
      refute html =~ ~s(aria-label="area_served)

      html = render_component(&Input.input/1, type: :string_list, field: form[:area_served])
      assert html =~ ~r/aria-label="Area served\b[^"]*\b1"/
    end

    # The row's name is the label's text, read out as shown
    test "a label with markup or an entity names each row by its text" do
      form = markets_form(%{"area_served" => ["Norway"]})

      html =
        render_component(&Input.string_list/1,
          field: form[:area_served],
          label: {:safe, "<em>Research</em> &amp; policy"}
        )

      assert html =~ ~s(aria-label="Research &amp; policy, row 1")
      refute html =~ "&amp;amp;"
      refute html =~ ~s(aria-label="&lt;em&gt;)
    end

    test "a hidden label names each row by the humanized field" do
      form = markets_form(%{"area_served" => ["Norway"]})
      html = render_component(&Input.string_list/1, field: form[:area_served], label: :hidden)

      assert html =~ ~s(aria-label="Area served, row 1")
      refute html =~ ~s(aria-label="hidden)
    end

    test "the Identity type config names each row by its translated label" do
      Gettext.put_locale(Brando.Gettext, "no")
      on_exit(fn -> Gettext.put_locale(Brando.Gettext, "en") end)

      form =
        %Brando.Sites.Identity{type: "organization", type_config: %Brando.Sites.Identity.TypeConfig{}}
        |> Ecto.Changeset.change()
        |> to_form(as: :identity)

      html =
        render_component(BrandoAdmin.Components.Form.Input.IdentityTypeConfig,
          id: "type-config",
          field: form[:type_config],
          label: "Type",
          instructions: nil
        )

      label = Gettext.with_locale(Brando.Gettext, "no", fn -> Gettext.gettext(Brando.Gettext, "Area served") end)
      assert html =~ ~s(aria-label="#{label}, rad 1")
    end

    test "an empty list renders only the empty row" do
      form = markets_form(%{})
      html = render_component(&Input.input/1, type: :string_list, field: form[:area_served])
      assert length(Regex.scan(~r/<input/, html)) == 1
    end
  end

  defmodule TestPlayback do
    use Ecto.Schema

    embedded_schema do
      field :autoplay, :boolean
      field :controls, :boolean
    end
  end

  describe "override_toggle_group/1" do
    # A block form round-trips through params, so `field.value` arrives as the
    # string the hidden input submitted rather than the changeset's boolean.
    # Strict `== true` drew an inherited `autoplay: true` as off, and the first
    # click then wrote `false` because `toggle_override` negates the changeset's
    # real value.
    # `field.value` is only a string when the cast records no change, i.e. when
    # the stored value already equals what the form submits — which is every
    # block that already carries its module template's settings.
    setup do
      form =
        %TestPlayback{autoplay: true, controls: false}
        |> cast(%{"autoplay" => "true", "controls" => "false"}, [:autoplay, :controls])
        |> to_form(as: :block_data)

      assert form[:autoplay].value == "true", "setup must produce a string value"

      %{form: form}
    end

    test "a true that came back as a string still renders the toggle on", %{form: form} do
      html = render_group([{form[:autoplay], "Autoplay", nil}])

      assert html =~ "override-toggle-btn active"
      assert html =~ ~s(value="true")
    end

    test "a false matching the record's value is not treated as an override", %{form: form} do
      html = render_group([{form[:controls], "Controls", nil}])

      refute html =~ "active"
      refute html =~ "override-reset-inline"
      refute html =~ "override-reset-all"
    end

    test "a false against a record that has the setting on is an override", %{form: form} do
      html = render_group([{form[:controls], "Controls", true}])

      assert html =~ "override-reset-inline"
      assert html =~ "override-reset-all"
    end

    defp render_group(fields) do
      render_component(&Input.override_toggle_group/1, %{
        label: "Video playback",
        target: "block-target",
        fields: fields
      })
    end
  end

  describe "AI" do
    # `ai:` on a Blueprint input runs as the action :generate
    defp generate_action do
      Brando.Blueprint.Forms.AIAction.generate([prompt: "Write a succinct meta description", context: [:title]], :ai)
    end

    defp render_input(fun, field, assigns) do
      form = %TestEntry{} |> cast(%{}, [:title, :body, :meta_description]) |> to_form(as: :page)
      render_component(fun, Map.merge(%{field: form[field], label: "Label", target: "form-target", opts: []}, assigns))
    end

    test "an input's Generate is an action whose result is a suggestion, not a button that writes the field" do
      put_test_env(Brando.AI, default_model: "openai:gpt-4o-mini", providers: [openai: [api_key: "test-openai-key"]])

      for fun <- [&Input.textarea/1, &Input.text/1] do
        html = render_input(fun, :meta_description, %{ai_actions: [generate_action()], form_id: "page_form"})

        assert html =~ ~s(phx-click="run_field_action")
        assert html =~ ~s(phx-value-action="generate")
        assert html =~ "Generate"
        assert html =~ ~s(data-testid="field-ai-suggestion")
        refute html =~ "ai_generate_input"
        refute html =~ "ai-generate-button"
      end
    end

    test "offers no action when no model is available" do
      put_test_env(Brando.AI, providers: [openai: [api_key: "test-openai-key"]])

      html = render_input(&Input.textarea/1, :meta_description, %{ai_actions: [generate_action()], form_id: "page_form"})

      refute html =~ "run_field_action"
    end

    test "Write with AI is on in an entry form's rich text that asks for it, when AI is configured" do
      put_test_env(Brando.AI, default_model: "openai:gpt-4o-mini", providers: [openai: [api_key: "test-openai-key"]])

      for write_with_ai <- [true, [prompt: "Keep it plain."]] do
        html = render_input(&Input.rich_text/1, :body, %{form_id: "page_form", opts: [write_with_ai: write_with_ai]})

        assert html =~ ~s(data-tiptap-ai="true")
        assert html =~ ~s(data-tiptap-field="body")
        assert html =~ ~s(name="page[body]")
      end
    end

    test "Write with AI is off by default, with write_with_ai: false, outside an entry form and without AI" do
      put_test_env(Brando.AI, default_model: "openai:gpt-4o-mini", providers: [openai: [api_key: "test-openai-key"]])

      assert render_input(&Input.rich_text/1, :body, %{form_id: "page_form"}) =~ ~s(data-tiptap-ai="false")

      assert render_input(&Input.rich_text/1, :body, %{form_id: "page_form", opts: [write_with_ai: false]}) =~
               ~s(data-tiptap-ai="false")

      assert render_input(&Input.rich_text/1, :body, %{opts: [write_with_ai: true]}) =~ ~s(data-tiptap-ai="false")

      put_test_env(Brando.AI, enabled: false, default_model: "openai:gpt-4o-mini")

      assert render_input(&Input.rich_text/1, :body, %{form_id: "page_form", opts: [write_with_ai: true]}) =~
               ~s(data-tiptap-ai="false")
    end
  end

  test "text input renders the placeholder attribute" do
    form =
      %TestEntry{}
      |> cast(%{}, [:title])
      |> to_form(as: :page)

    html =
      render_component(&Input.text/1, %{
        field: form[:title],
        label: "Title",
        placeholder: "Enter a title"
      })

    assert html =~ ~s(placeholder="Enter a title")
  end

  test "a disclosed text field renders open while it has an error" do
    changeset = cast(%TestEntry{}, %{}, [:title])
    errored = Ecto.Changeset.add_error(changeset, :title, "can't be blank")

    for {changeset, open?} <- [{changeset, false}, {errored, true}] do
      form = to_form(%{changeset | action: :validate}, as: :page)
      html = render_component(&Input.disclosed_text/1, %{field: form[:title], label: "Key", opts: []})

      assert html =~ ~s(<div id="page_title-disclosure")
      assert html =~ ~r/<div id="page_title-disclosure"[^>]* data-open[ >]/ == open?
    end
  end

  test "password confirmation accepts the HTML-safe labels produced by Blueprint forms" do
    form = to_form(%{"password" => nil, "password_confirmation" => nil}, as: :user)

    for label <- ["Password", Phoenix.HTML.raw("Password")] do
      html =
        render_component(&Input.password/1, %{
          field: form[:password],
          label: label,
          opts: [confirmation: true]
        })

      assert html =~ "Password [confirm]"
      assert html =~ ~s(for="user_password_confirmation")
      assert html =~ ~s(name="user[password_confirmation]")
    end
  end

  test "password inputs never render the stored value, only what was typed" do
    stored = %Brando.Users.User{password: "$2b$12$storedhashstoredhash"}

    untouched = stored |> Ecto.Changeset.change() |> to_form(as: :user)

    html =
      render_component(&Input.password/1, %{field: untouched[:password], label: "Password", opts: [confirmation: true]})

    refute html =~ "storedhash"

    typed =
      stored
      |> cast(%{"password" => "typed-pass", "password_confirmation" => "typed-conf"}, [:password])
      |> to_form(as: :user)

    html = render_component(&Input.password/1, %{field: typed[:password], label: "Password", opts: [confirmation: true]})

    assert html =~ ~s(value="typed-pass")
    assert html =~ ~s(value="typed-conf")
  end
end
