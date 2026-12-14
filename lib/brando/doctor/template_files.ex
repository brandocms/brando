defmodule Brando.Doctor.TemplateFiles do
  @moduledoc false
  # Only literal definitions. Reading a whole bundle would lose every
  # template when just one definition, asset or cross-reference is invalid.
  alias Brando.Content.Definition.{Reader, Value}
  alias Phoenix.LiveView.HTMLEngine

  @doc "Templates in a definition directory, labelled relative to the application."
  def read(root, directory) do
    {files, errors} = directory |> Path.expand(root) |> files() |> Enum.split_with(&is_binary/1)
    paths = Enum.map(files, &Path.relative_to(&1, root))
    unreadable = for {:error, path} <- errors, do: {Path.relative_to(path, root), :unreadable}
    templates(paths, &File.read!(Path.expand(&1, root))) ++ unreadable
  end

  # As in the definition reader, do not follow symlinks. A site's directory
  # is the boundary even when template_file names a relative path.
  defp files(path) do
    case File.lstat(path) do
      {:ok, %{type: :regular}} -> [path]
      {:ok, %{type: :directory}} -> path |> File.ls!() |> Enum.sort() |> Enum.flat_map(&files(Path.join(path, &1)))
      {:error, :enoent} -> []
      _ -> [{:error, path}]
    end
  rescue
    File.Error -> [{:error, path}]
  end

  @doc "Reads on-disk or pending files without compiling a definition."
  def templates(paths, read!) do
    available = Map.new(paths, &{Path.expand(&1), &1})

    paths
    |> Enum.flat_map(fn path ->
      case Path.extname(path) do
        ".exs" -> definition(path, available, read!)
        ".liquid" -> [{path, :file, :liquid}]
        _ -> []
      end
    end)
    |> Enum.uniq()
    |> Enum.map(fn
      {path, :file, engine} -> {path, liquid(engine, read_template(path, read!))}
      inline -> inline
    end)
  end

  @doc """
  Extracts the template's own Liquid without evaluating code. The HEEx
  adapter runs Liquid in literal markup. Values printed by an expression
  are inert.
  """
  def liquid(:heex, code) when is_binary(code) do
    code
    |> Phoenix.LiveView.TagEngine.Parser.tokenize(tag_handler: HTMLEngine)
    |> Enum.flat_map(fn
      {:text, text, _} -> [text]
      {:tag, _, attrs, _} -> Enum.flat_map(attrs, &attribute_text/1)
      _ -> []
    end)
    |> Enum.join(" ")
  rescue
    _ -> :unreadable
  end

  def liquid(_, code), do: code

  # HEEx compiles the literal parts of an HTML attribute into static text.
  # Component arguments and the dynamic parts of attributes are values.
  defp attribute_text({_, {:string, value, _}, _}), do: [value]

  defp attribute_text({name, {:expr, code, meta}, _}) when is_binary(name) do
    with {:ok, ast} <- Code.string_to_quoted(code, existing_atoms_only: true, emit_warnings: false),
         {:attributes, [{^name, parts}]} <- HTMLEngine.handle_attributes([{name, ast}], line: meta.line) do
      Enum.filter(parts, &is_binary/1)
    else
      _ -> []
    end
  end

  defp attribute_text(_), do: []

  defp read_template(path, read!) do
    read!.(path)
  rescue
    _ -> :unreadable
  end

  defp definition(path, available, read!) do
    spec = Reader.parse!(read!.(path), path)

    templates =
      Enum.map(spec.templates, fn
        %{file: false, source: code, engine: engine} ->
          {path, liquid(engine, code)}

        %{file: true, source: file, engine: engine} ->
          case Map.fetch(available, Path.expand(file, Path.dirname(path))) do
            {:ok, target} -> {target, :file, engine}
            :error -> {path, :unreadable}
          end
      end)

    refs =
      for ref <- spec.refs,
          code = ref_value(ref),
          do: {"#{path} (#{ref.name})", code}

    templates ++ refs
  rescue
    _ -> [{path, :unreadable}]
  end

  defp ref_value(ref) do
    data = Map.merge(Value.object(ref.config), Value.object(ref.default))
    ref_code(to_string(ref.type), data)
  rescue
    _ -> :unreadable
  end

  @doc "The Liquid source of a stored or file-defined ref, including an SVG a media ref lets the editor choose."
  def ref_code("html", %{"text" => text}), do: text
  def ref_code("svg", %{"code" => code}), do: code

  def ref_code("media", %{"available_blocks" => types, "template_svg" => %{"code" => code}}) when is_list(types) do
    if "svg" in types, do: code
  end

  def ref_code(_, _), do: nil
end
