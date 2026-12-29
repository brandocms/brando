defmodule Brando.Test.Forms do
  @moduledoc """
  Drive an entry's admin form in a LiveView test: open it, fill fields by
  their blueprint names, add blocks, save and read the validation errors.
  Imported by `use Brando.Test`; see `Brando.Test`.

      {view, _html} = open_form(conn, MyApp.Projects.Project)
      fill_form(view, MyApp.Projects.Project, title: "Example Hotel", client: client.id)
      add_block(view, MyApp.Projects.Project, text_module)
      assert {:ok, _path} = save_form(view, MyApp.Projects.Project)

  The form must be mounted by a logged-in user (`Brando.Test.log_in_as/2`),
  and the test must not be `async`: the form's LiveView reads the test's data
  through a shared SQL sandbox.
  """

  import ExUnit.Assertions, only: [flunk: 1]

  # lazy_html is optional for Brando (see `Brando.HTML.Tree`); LiveView tests
  # need it too.
  @compile {:no_warn_undefined, if(Code.ensure_loaded?(LazyHTML), do: [], else: [LazyHTML])}

  alias Brando.Blueprint.{Assets, Attributes, Relations}
  alias Phoenix.LiveViewTest

  @doc """
  The admin path and form id for an entry (its update form) or a schema (its
  create form). `path:` and `form_id:` override them, for a named form.
  """
  @spec form_target(struct() | module(), keyword()) :: {String.t(), String.t()}
  def form_target(schema_or_entry, opts \\ [])

  def form_target(%schema{id: id}, opts),
    do: {opts[:path] || schema.__admin_route__(:update, [id]), opts[:form_id] || form_id(schema)}

  def form_target(schema, opts) when is_atom(schema),
    do: {opts[:path] || schema.__admin_route__(:create, []), opts[:form_id] || form_id(schema)}

  @doc "The id of the form component for `schema`'s default form, such as `\"project_form\"`."
  @spec form_id(module()) :: String.t()
  def form_id(schema), do: "#{schema.__naming__().singular}_form"

  @doc "The params key the form posts `schema`'s fields under, such as `\"project\"`."
  @spec form_name(module()) :: String.t()
  def form_name(schema), do: schema |> Module.split() |> List.last() |> Macro.underscore()

  @doc """
  Re-render `view` until `selector` matches, and return the HTML. Fails the
  test after `timeout` milliseconds, by default `wait_limit/1`.
  """
  @spec await_selector(struct(), String.t(), non_neg_integer()) :: String.t()
  def await_selector(view, selector, timeout \\ wait_limit()) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_await_selector(view, selector, deadline)
  end

  @doc """
  How long the form helpers wait by default: as long as an `assert_receive`
  waits (ExUnit's `:assert_receive_timeout`), but never less than 2 seconds,
  since ExUnit's own default of 100 ms is too short for a form to render.
  """
  @spec wait_limit(non_neg_integer()) :: non_neg_integer()
  def wait_limit(configured \\ ExUnit.configuration()[:assert_receive_timeout]), do: max(configured, 2_000)

  defp do_await_selector(view, selector, deadline) do
    html = LiveViewTest.render(view)

    cond do
      html |> LazyHTML.from_document() |> LazyHTML.query(selector) |> Enum.any?() ->
        html

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("`#{selector}` never appeared in the rendered LiveView")

      true ->
        Process.sleep(20)
        do_await_selector(view, selector, deadline)
    end
  end

  @doc """
  Fill fields of `schema`'s form, as typing would (a `phx-change`), and return
  the rendered HTML. `attrs` are named as in the blueprint: attributes, assets
  and relations, where a `belongs_to` relation takes the related id.

      fill_form(view, Project, title: "Example Hotel", status: :draft, client: client.id)

  The values go with the change event, over the form's own, as the browser
  sends a value its script set: a select or a date input keeps its value in
  a hidden input, which `Phoenix.LiveViewTest.form/3` would refuse a new
  value for. Raises for a name the blueprint does not have.
  """
  @spec fill_form(struct(), module(), map() | keyword(), keyword()) :: String.t()
  def fill_form(view, schema, attrs, opts \\ []) do
    view
    |> LiveViewTest.form("##{opts[:form_id] || form_id(schema)}_form")
    |> LiveViewTest.render_change(form_params(schema, attrs))

    # The reply can precede the entry fields' queued validation patch.
    LiveViewTest.render(view)
  end

  @doc ~S|`attrs` as the form posts them: `%{"project" => %{"title" => …}}`.|
  @spec form_params(module(), map() | keyword()) :: map()
  def form_params(schema, attrs) do
    fields = Map.new(attrs, fn {name, value} -> {field_key(schema, name), param(value)} end)
    %{form_name(schema) => fields}
  end

  defp field_key(schema, name) do
    name = if is_binary(name), do: String.to_existing_atom(name), else: name

    cond do
      Attributes.__attribute__(schema, name) -> to_string(name)
      relation = Relations.__relation__(schema, name) -> relation_key(relation)
      Assets.__asset__(schema, name) -> "#{name}_id"
      foreign_key?(schema, name) -> to_string(name)
      true -> raise ArgumentError, "#{inspect(schema)} has no field #{inspect(name)}"
    end
  end

  # `client_id` for the `belongs_to` relation or the asset `client`
  defp foreign_key?(schema, name) do
    belongs_to = for %{type: :belongs_to, name: relation} <- Relations.__relations__(schema), do: relation
    assets = for %{name: asset} <- Assets.__assets__(schema), do: asset

    Enum.any?(belongs_to ++ assets, &("#{&1}_id" == to_string(name)))
  end

  defp relation_key(%{type: :belongs_to, name: name}), do: "#{name}_id"
  defp relation_key(%{name: name}), do: to_string(name)

  defp param(value) when is_atom(value) and not is_boolean(value) and not is_nil(value), do: to_string(value)
  defp param(%{__struct__: _} = value), do: value
  defp param(value) when is_map(value), do: Map.new(value, fn {key, v} -> {to_string(key), param(v)} end)
  defp param(value), do: value

  @doc """
  Add a block from `module` to the form's block field, as picking it in the
  block editor does, and return the new block's uid once it is shown.

  Options: `field:` (the schema's first block field by default),
  `sequence:` (the position; the end by default) and `form_id:`. It waits
  `wait_limit/1` for the block editor and for the new block.

  """
  @spec add_block(struct(), module(), Brando.Content.Module.t() | integer(), keyword()) :: String.t()
  def add_block(view, schema, module, opts \\ []) do
    field = opts[:field] || schema.__blocks_fields__() |> List.first() |> Map.fetch!(:name)
    field_id = "#{opts[:form_id] || form_id(schema)}-blocks-#{field}"
    # The block editor renders a moment after the form.
    await_selector(view, "##{field_id}-wrapper")
    known = block_uids(view, field_id)

    Phoenix.LiveView.send_update(view.pid, BrandoAdmin.Components.Form.BlockField,
      id: field_id,
      event: "insert_block",
      sequence: Keyword.get(opts, :sequence, :end),
      module_id: module_id(module)
    )

    await_new_block(view, field_id, known, System.monotonic_time(:millisecond) + wait_limit())
  end

  @doc """
  Bring the blocks of a long entry to the page, as scrolling through them does,
  and return the rendered HTML.

  An entry opens with its first 20 blocks, those inside other blocks counted,
  and a button with its name for each of the others. A test that reads or fills
  one of those asks for it first:

      show_blocks(view, Project)
      show_blocks(view, Project, uids: [block.uid])

  Options: `uids:` (every block by default), `field:` (the schema's first block
  field by default) and `form_id:`.
  """
  @spec show_blocks(struct(), module(), keyword()) :: String.t()
  def show_blocks(view, schema, opts \\ []) do
    field = opts[:field] || schema.__blocks_fields__() |> List.first() |> Map.fetch!(:name)
    field_id = "#{opts[:form_id] || form_id(schema)}-blocks-#{field}"
    await_selector(view, "##{field_id}-window")
    do_show_blocks(view, field_id, opts[:uids], System.monotonic_time(:millisecond) + wait_limit())
  end

  defp do_show_blocks(view, field_id, wanted, deadline) do
    html = LiveViewTest.render(view)

    case missing_blocks(html, field_id, wanted) do
      [] ->
        html

      uids ->
        if System.monotonic_time(:millisecond) >= deadline, do: flunk("the blocks in ##{field_id} never appeared")

        view
        |> LiveViewTest.element("##{field_id}-window")
        |> LiveViewTest.render_hook("show_blocks", %{"uids" => uids, "request" => 0})

        do_show_blocks(view, field_id, wanted, deadline)
    end
  end

  # Each placeholder lists the block it stands for and those in it
  defp missing_blocks(html, field_id, wanted) do
    missing =
      html
      |> LazyHTML.from_document()
      |> LazyHTML.query("##{field_id}-wrapper [data-block-placeholder]")
      |> LazyHTML.attribute("data-blocks")
      |> Enum.flat_map(&String.split/1)

    if wanted, do: Enum.filter(wanted, &(&1 in missing)), else: missing
  end

  defp module_id(%{id: id}), do: id
  defp module_id(id) when is_integer(id), do: id

  defp await_new_block(view, field_id, known, deadline) do
    case block_uids(view, field_id) -- known do
      [uid | _] ->
        uid

      [] ->
        if System.monotonic_time(:millisecond) >= deadline, do: flunk("the new block never appeared in ##{field_id}")
        Process.sleep(20)
        await_new_block(view, field_id, known, deadline)
    end
  end

  defp block_uids(view, field_id) do
    view
    |> LiveViewTest.render()
    |> LazyHTML.from_document()
    |> LazyHTML.query("##{field_id}-wrapper [data-block-uid]")
    |> LazyHTML.attribute("data-block-uid")
    |> Enum.uniq()
  end

  @doc """
  Save the form, with `attrs` filled in first (see `fill_form/4`).

  Saving is two submits on a form with block fields or transformers, as in
  the browser: the first collects them and the second writes. A form
  without either writes on the first. Returns `{:ok, path}` with the path the form went to
  after saving, or `{:error, errors}` with the validation errors the form
  shows, by field (see `form_errors/2`).

  Each submit waits for the form's answer: `b:submit` when it has collected
  its block fields and transformers, a redirect when it saved, or
  `b:scroll_to_first_error` when it refused the save and marked the fields.
  `timeout:` (by default `wait_limit/1`) is how long a submit waits for a
  form that gives none of these. A refusal the view sent before this save
  (a submit the test made itself) is discarded first, but a live preview
  refused while the save waits sends the same event, after a delay, and is
  taken for the save's refusal.
  """
  @spec save_form(struct(), module(), map() | keyword(), keyword()) ::
          {:ok, String.t()} | {:error, %{atom() => [String.t()]}}
  def save_form(view, schema, attrs \\ %{}, opts \\ []) do
    selector = "##{opts[:form_id] || form_id(schema)}_form"
    params = form_params(schema, attrs)
    timeout = Keyword.get_lazy(opts, :timeout, &wait_limit/0)
    submit = fn -> view |> LiveViewTest.form(selector) |> LiveViewTest.render_submit(params) end

    discard_refusals(view)
    submit.()

    result =
      case await_save(view, timeout) do
        :collected ->
          submit.()
          await_save(view, timeout)

        result ->
          result
      end

    case result do
      {:ok, to} -> {:ok, to}
      _not_saved -> shown_errors(view, schema)
    end
  end

  defp shown_errors(view, schema) do
    case form_errors(view, schema) do
      errors when errors == %{} ->
        flunk("the form neither saved nor showed an error; the log has the changeset errors")

      errors ->
        {:error, errors}
    end
  end

  defp discard_refusals(%{proxy: {ref, _topic, _}} = view) do
    receive do
      {^ref, {:push_event, "b:scroll_to_first_error", _}} -> discard_refusals(view)
    after
      0 -> :ok
    end
  end

  # The form answers a submit with `b:submit` when it has collected its block
  # fields and transformers, with a redirect when it saved, and with
  # `b:scroll_to_first_error` when it refused the save.
  defp await_save(%{proxy: {ref, topic, _}}, timeout) do
    receive do
      {^ref, {:push_event, "b:submit", _}} -> :collected
      {^ref, {kind, ^topic, %{to: to}}} when kind in [:redirect, :live_redirect] -> {:ok, to}
      {^ref, {:push_event, "b:scroll_to_first_error", _}} -> :refused
    after
      timeout -> :not_saved
    end
  end

  @doc """
  The validation errors `view` (or rendered `html`) shows for `schema`'s
  form, as a map of field names to messages. Only fields the editor has
  touched show errors, as in the browser, and the status once a save has
  failed on it. After a failed save, a field the form does not draw has its
  errors here too; the editor reads them in the save's error dialog.
  """
  @spec form_errors(struct() | String.t(), module()) :: %{atom() => [String.t()]}
  def form_errors(%LiveViewTest.View{} = view, schema), do: view |> LiveViewTest.render() |> form_errors(schema)

  def form_errors(html, schema) when is_binary(html) do
    prefix = form_name(schema) <> "_"

    html
    |> LazyHTML.from_document()
    |> LazyHTML.query(".field-errors[id$='-error']")
    |> Enum.reduce(%{}, fn element, errors ->
      [id] = LazyHTML.attribute(element, "id")
      field = id |> String.trim_trailing("-error") |> String.replace_prefix(prefix, "")
      messages = element |> LazyHTML.query(".field-error") |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))

      if messages == [],
        do: errors,
        else: Map.update(errors, field_atom(field), messages, &(&1 ++ messages))
    end)
  end

  defp field_atom(field) do
    String.to_existing_atom(field)
  rescue
    ArgumentError -> field
  end
end
