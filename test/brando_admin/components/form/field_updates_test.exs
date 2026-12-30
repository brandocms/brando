defmodule BrandoAdmin.Components.Form.FieldUpdatesTest do
  use ExUnit.Case, async: true
  use Phoenix.Component

  alias Brando.Blueprint.Forms.Fieldset
  alias Brando.Blueprint.Forms.Input
  alias Brando.Blueprint.Forms.Tab
  alias Brando.Pages.Page
  alias BrandoAdmin.Components.Form
  alias BrandoAdmin.Components.Form.Fields
  alias BrandoAdmin.Components.Form.FieldState
  alias BrandoAdmin.Components.Form.Input.Select
  alias BrandoAdmin.Components.Form.Subform
  alias Ecto.Changeset
  alias Phoenix.LiveView.Diff
  alias Phoenix.LiveView.Socket

  defmodule Row do
    @moduledoc false
    use Ecto.Schema

    embedded_schema do
      field :title, :string
      field :credit, :string
      field :kind, :string
    end
  end

  defmodule Document do
    @moduledoc false
    use Ecto.Schema

    embedded_schema do
      embeds_many :rows, Row
    end
  end

  defp entry(assigns) do
    ~H"""
    <Form.form_tabs
      tabs={[%Tab{name: "Main", fields: [%Fieldset{fields: @inputs}]}]}
      active_tab="Main"
      form={@form}
      schema={Page}
      form_id="page_form"
      form_cid={nil}
      current_user={nil}
      read_only_text={%{}}
      read_generation={0}
      source_locked={false}
    />
    """
  end

  # Exercise the inputs_for slot, which marks even a constant prop changed.
  defp rows(assigns) do
    ~H"""
    <.inputs_for :let={row} field={@form[:rows]} skip_hidden>
      <Subform.Field.list
        inputs={@inputs}
        cardinality={:many}
        table
        sub_form={row}
        path={[:rows, row.index]}
        parent_form_id="doc_form"
        subform_id="doc-rows"
        current_user={nil}
        read_generation={0}
      />
    </.inputs_for>
    """
  end

  defp patch(render, inputs, before, after_form) do
    {diff, _, _} = update_fields(render, inputs, before, after_form)
    Jason.encode!(diff)
  end

  defp update_fields(render, inputs, before, after_form) do
    socket = assign(%Socket{}, form: before, inputs: inputs)
    {_, prints, components} = Diff.render(socket, render.(socket.assigns), Diff.new_fingerprints(), Diff.new_components())

    socket = socket |> Phoenix.LiveView.Utils.clear_changed() |> assign(:form, after_form)
    Diff.render(socket, render.(socket.assigns), prints, components)
  end

  defp page(attrs) do
    %Page{} |> Changeset.change(attrs) |> to_form(as: :page, action: :validate)
  end

  defp input(name, type \\ :text, opts \\ []), do: %Input{name: name, type: type, opts: opts}

  defp site_input(assigns) do
    ~H"""
    <output>{"Site title #{@field.form[:title].value}"}</output>
    """
  end

  test "a key draws its input, declared dependents and an opaque site input" do
    opts = [options: fn form, _ -> [%{value: "x", label: form[:title].value}] end, options_depends_on: [:title]]

    inputs = [
      input(:title),
      input(:css_classes),
      input(:template, :select, opts),
      input(:meta_title, &site_input/1),
      input(:meta_description, :text, show_if: {:title, "Shown"}),
      input(:meta_canonical_url, :text, hidden: fn form -> form[:title].value == "Old" end)
    ]

    {diff, _, _} = update_fields(&entry/1, inputs, page(title: "Old", template: "x"), page(title: "Shown", template: "x"))
    patch = Jason.encode!(diff)
    assert patch =~ "page_title"
    # The option the select shows
    assert Jason.encode!(diff.c) =~ "Shown"
    assert patch =~ "Site title Shown"
    assert patch =~ "page_meta_description"
    assert patch =~ "page_meta_canonical_url"
    refute patch =~ "page_css_classes"
  end

  test "a select and slug skip edits unrelated to their options" do
    options = fn form, _ -> [%{value: "x", label: form[:title].value}] end
    prefix = fn cs -> Changeset.get_field(cs, :title) <> "/" end

    inputs = [
      input(:css_classes),
      input(:uri, :slug, prefix: prefix),
      input(:template, :select, options: options, options_depends_on: [:title])
    ]

    before = page(title: "Old", template: "x")
    patch = patch(&entry/1, inputs, before, page(title: "Old", template: "x", css_classes: "red"))
    assert patch =~ "page_css_classes"
    refute patch =~ "page_template"
    refute patch =~ "page_uri"
    assert patch(&entry/1, inputs, before, page(title: "New", template: "x")) =~ "New/"
  end

  for refresh <- [:open, :force] do
    test "a select's #{refresh} reads fields outside the automatic refresh list" do
      options = fn form, _ ->
        label = "#{form[:json_ld_type].value} in #{form[:language].value}"
        send(self(), {:loaded, label})
        [%{value: "x", label: label}]
      end

      {dependencies, attrs, expected} =
        case unquote(refresh) do
          :open -> {[:language], [json_ld_type: "Article"], "Article in en"}
          :force -> {[:json_ld_type], [language: "no"], "WebPage in no"}
        end

      inputs = [input(:template, :select, options: options, options_depends_on: dependencies)]
      initial = [template: "x", language: "en", json_ld_type: "WebPage"]
      {diff, _, {components, _, _}} = update_fields(&entry/1, inputs, page(initial), page(Keyword.merge(initial, attrs)))
      assert_received {:loaded, "WebPage in en"}
      refute_received {:loaded, _}
      refute Jason.encode!(diff) =~ "page_template"

      [{_, {Select, _, assigns, _, _}}] = Map.to_list(components)
      socket = %Socket{assigns: assigns}

      case unquote(refresh) do
        :open ->
          {:noreply, opening} = Select.handle_event("toggle_modal", %{}, socket)
          assert_received {:phoenix, :send_update, {_, %{action: :open_options} = update}}
          Select.update(update, opening)

        :force ->
          Select.update(%{action: :force_refresh_options}, socket)
      end

      assert_received {:loaded, ^expected}
    end
  end

  test "an options function sees the latest form unless it declares its dependencies" do
    dynamic = fn form, _ -> [%{value: "x", label: "For #{form[:title].value}"}] end
    fixed = fn _, _ -> [%{value: "x", label: "Fixed"}] end

    inputs = [
      input(:title),
      input(:template, :radios, options: dynamic),
      input(:json_ld_type, :radios, options: fixed, options_depends_on: [])
    ]

    patch = patch(&entry/1, inputs, page(title: "Old"), page(title: "New"))
    assert patch =~ "For New"
    refute patch =~ "page_json_ld_type"
  end

  test "error visibility follows use of a field even when its value and errors stay the same" do
    cs = %Page{} |> Changeset.change() |> Changeset.add_error(:title, "needs a title") |> Map.put(:action, :validate)
    unused = to_form(%{cs | params: %{"title" => "", "_unused_title" => ""}}, as: :page)
    used = to_form(%{cs | params: %{"title" => ""}}, as: :page)
    inputs = [input(:title), input(:css_classes)]
    patch = patch(&entry/1, inputs, unused, used)
    assert patch =~ "needs a title"
    refute patch =~ "page_css_classes"
    assert patch(&entry/1, inputs, used, %{used | errors: []}) =~ "page_title"
  end

  test "media follows the submitted id and its errors even with the same association" do
    image = input(:meta_image, :image)
    before = page(meta_image_id: 1)
    after_form = page(meta_image_id: 2)
    assert before[:meta_image].value == after_form[:meta_image].value
    state = FieldState.for_input(after_form, image)
    refute FieldState.for_input(before, image) == state
    refute FieldState.for_input(%{after_form | errors: [meta_image_id: {"bad image", []}]}, image) == state
    assert FieldState.for_input(page(meta_image_id: 2, title: "New title"), image) == state
  end

  test "a row can switch between two conditional declarations of the same input" do
    inputs = [input(:title, :text, show_if: {:kind, "line"}), input(:title, :textarea, show_if: {:kind, "paragraph"})]
    form = fn kind -> to_form(Changeset.change(%Document{rows: [%Row{kind: kind, title: "Body"}]}), as: :document) end
    patch = patch(&rows/1, inputs, form.("line"), form.("paragraph"))
    assert patch =~ "textarea"
    assert patch =~ "Body"
    assert patch =~ "data-hidden"
  end

  test "a string list retains interior blanks even when both lists cast to the same value" do
    form = fn rows ->
      %Brando.Sites.Service{}
      |> Changeset.cast(%{"alternate_names" => rows}, [:alternate_names])
      |> to_form(as: :service, action: :validate)
    end

    before = form.(["First", "Second"])
    after_form = form.(["First", "", "Second"])
    assert before[:alternate_names].value == after_form[:alternate_names].value
    diff = patch(&entry/1, [input(:alternate_names, :string_list)], before, after_form)
    assert diff =~ "Second"
    # Three rows and the trailing input for adding another.
    assert diff =~ "Alternate names, row 4"
  end

  test "a changeset that keeps the previous choice corrects the control the editor clicked" do
    form = fn choice ->
      %Page{}
      |> Changeset.cast(choice, [:json_ld_type, :has_url, :status])
      |> Changeset.change(json_ld_type: "Article", has_url: false, status: :draft)
      |> to_form(as: :page, action: :validate)
    end

    choices = [%{label: "Article", value: "Article"}, %{label: "Profile", value: "ProfilePage"}]
    before = form.(%{"json_ld_type" => "Article", "has_url" => "false", "status" => "draft"})
    after_form = form.(%{"json_ld_type" => "ProfilePage", "has_url" => "true", "status" => "published"})

    inputs = [
      input(:json_ld_type, :radios, options: choices),
      input(:json_ld_type, :select, options: choices),
      input(:has_url, :toggle),
      input(:has_url, :checkbox),
      input(:status, :status),
      input(:status, :status, compact: true)
    ]

    for input <- inputs do
      assert before[input.name].value == after_form[input.name].value
      diff = patch(&entry/1, [input], before, after_form)
      assert diff =~ "page_#{input.name}"
      if input.type in [:radios, :status], do: assert(diff =~ "checked")
    end
  end

  test "a saved or unsaved row redraws its own cells and keeps the column of a hidden input" do
    inputs = [input(:title), input(:credit), input(:kind, :text, show_if: {:title, "Show"})]

    for id <- [Ecto.UUID.generate(), nil] do
      form = fn title ->
        rows = [%Row{title: "Unchanged"}, %Row{id: id, title: title, credit: "Unchanged"}]
        to_form(Changeset.change(%Document{rows: rows}), as: :document)
      end

      patch = patch(&rows/1, inputs, form.("Old"), form.("Show"))
      assert patch =~ "document_rows_1_title"
      assert patch =~ "document_rows_1_kind"
      refute patch =~ "document_rows_1_credit"
      refute patch =~ "document_rows_0_"
      assert patch(&rows/1, inputs, form.("Show"), form.("Hide")) =~ "data-hidden"
    end
  end

  test "a later parent render cannot undo typing, and queued edits cannot undo a reset" do
    ref = make_ref()
    seed = %{seed: %{ref: ref, form: page(title: "Old")}}
    edit = %{ref: ref, form: page(title: "Edited")}
    {:ok, socket} = Fields.update(seed, %Socket{})
    {:ok, socket} = Fields.update(edit, socket)
    {:ok, socket} = Fields.update(seed, socket)
    assert socket.assigns.form[:title].value == "Edited"

    {:ok, socket} = Fields.update(%{seed: %{ref: make_ref(), form: page(title: "Old")}}, socket)
    {:ok, socket} = Fields.update(edit, socket)
    assert socket.assigns.form[:title].value == "Old"
  end
end
