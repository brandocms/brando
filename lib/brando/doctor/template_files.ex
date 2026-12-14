defmodule Brando.Doctor.TemplateFiles do
  @moduledoc false
  # Only literal definitions. Reading a whole bundle would lose every
  # template when just one definition, asset or cross-reference is invalid.
  alias Brando.Content.Definition.{Reader, Value}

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

  # The HEEx adapter runs Liquid written by the template itself. Values
  # printed by an expression are inert. Tokenize without evaluating code.
  @doc false
  def liquid(:heex, code) when is_binary(code) do
    case EEx.tokenize(code) do
      {:ok, tokens} -> Enum.join(for({:text, text, _} <- tokens, do: text), " ")
      _ -> :unreadable
    end
  rescue
    _ -> :unreadable
  end

  def liquid(_, code), do: code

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
          field = ref_field(to_string(ref.type)),
          do: {"#{path} (#{ref.name})", ref_value(ref, field)}

    templates ++ refs
  rescue
    _ -> [{path, :unreadable}]
  end

  defp ref_field("html"), do: "text"
  defp ref_field("svg"), do: "code"
  defp ref_field(_), do: nil

  defp ref_value(ref, field) do
    Value.object(ref.config)[field] || Value.object(ref.default)[field]
  rescue
    _ -> :unreadable
  end
end
