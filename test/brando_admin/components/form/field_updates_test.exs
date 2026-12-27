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
    socket = assign(%Socket{}, form: before, inputs: inputs)
    {_, prints, components} = Diff.render(socket, render.(socket.assigns), Diff.new_fingerprints(), Diff.new_components())

    socket = socket |> Phoenix.LiveView.Utils.clear_changed() |> assign(:form, after_form)
    {patch, _, _} = Diff.render(socket, render.(socket.assigns), prints, components)
    Jason.encode!(patch)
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

    patch = patch(&entry/1, inputs, page(title: "Old", template: "x"), page(title: "Shown", template: "x"))
    assert patch =~ "page_title"
    assert patch =~ "page_template"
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
