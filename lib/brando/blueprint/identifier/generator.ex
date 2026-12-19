defmodule Brando.Blueprint.Identifier.Generator do
  @moduledoc """
  Generates identifier structs from blueprint entries at runtime.

  This module handles the runtime generation of `Brando.Content.Identifier`
  structs from entry data using parsed Liquex templates.
  """

  alias Brando.Blueprint.Identifier.Template
  alias Brando.Content.Identifier
  alias Brando.Utils
  alias Brando.Villain

  @doc """
  Creates an Identifier struct from an entry using the parsed Liquex template.

  Called by the generated `__identifier__/2` function in blueprints.

  ## Options

  - `:skip_cover` - If `true`, skips cover image extraction (default: `false`)

  ## Examples

      iex> generate(MyApp.Blog.Article, article, parsed_template, [])
      %Brando.Content.Identifier{
        entry_id: 1,
        title: "My Article",
        status: :published,
        ...
      }
  """
  @spec generate(module(), map(), Template.prepared() | Liquex.document_t() | String.t(), keyword()) :: Identifier.t()
  def generate(module, entry, parsed_identifier, opts \\ [])

  def generate(module, entry, parsed_identifier, opts) when is_list(parsed_identifier) do
    generate(module, entry, Template.prepare(parsed_identifier), opts)
  end

  def generate(module, entry, {scope, parsed_identifier}, opts) do
    context =
      if scope == :entry_only and not Liquex.Drop.drop?(entry) do
        %{}
        |> Villain.create_context()
        |> Liquex.Context.assign("entry", entry)
        |> Villain.Markdown.put_template_flag(true)
      else
        Villain.plain_context(entry)
      end

    {result, _} = Liquex.Render.render!([], parsed_identifier, context)
    generate(module, entry, Enum.join(result), opts)
  end

  def generate(module, entry, title, opts) when is_binary(title) do
    build_identifier(module, entry, String.trim(title), opts)
  end

  defp build_identifier(module, entry, title, opts) do
    skip_cover = Keyword.get(opts, :skip_cover, false)
    status = Map.get(entry, :status, nil)
    language = normalize_language(module, Map.get(entry, :language, nil))

    cover = if skip_cover, do: nil, else: extract_cover(cover_asset(module), entry)
    updated_at = extract_updated_at(entry)
    url = extract_url(entry)
    external_url = extract_external_url(entry)

    %Identifier{
      entry_id: entry.id,
      title: title,
      status: status,
      language: language,
      cover: cover,
      schema: module,
      updated_at: updated_at,
      url: url,
      external_url: external_url
    }
  end

  @doc """
  Extracts cover image URL from an entry's image asset.

  Handles `nil` values, not-loaded associations (by preloading them),
  and returns the thumb-sized URL.

  ## Examples

      iex> extract_cover(%{name: :cover}, %{cover: %Image{...}})
      "/media/images/thumb/image.jpg"

      iex> extract_cover(nil, entry)
      nil
  """
  @spec extract_cover(map() | nil, map() | nil) :: String.t() | nil
  def extract_cover(field, entry) do
    case cover_image(field, entry) do
      nil -> nil
      cover -> Utils.img_url(cover, :thumb, prefix: Utils.media_url())
    end
  end

  @doc """
  The image an entry's identifier takes its cover from, preloaded, or `nil`:
  the first content image asset of `module`, else its meta image. For callers
  that need a size other than the identifier's stored thumb.
  """
  @spec cover_image(module(), map() | nil) :: Brando.Images.Image.t() | nil
  def cover_image(nil, _), do: nil
  def cover_image(_, nil), do: nil
  def cover_image(module, entry) when is_atom(module), do: cover_image(cover_asset(module), entry)

  def cover_image(%{name: field_name} = field, entry) do
    case Map.get(entry, field_name) do
      %Ecto.Association.NotLoaded{} -> cover_image(field, Brando.Repo.preload(entry, field_name))
      cover -> cover
    end
  end

  defp cover_asset(module), do: module |> get_ordered_image_assets() |> List.first()

  defp normalize_language(_module, nil), do: nil

  defp normalize_language(module, language) do
    case enum_languages(module) do
      [] -> normalize_existing_language(module, language)
      languages -> normalize_enum_language(module, language, languages)
    end
  end

  defp enum_languages(module) do
    if function_exported?(module, :__schema__, 1) and
         match?({:parameterized, {Ecto.Enum, _}}, module.__schema__(:type, :language)) do
      Ecto.Enum.values(module, :language)
    else
      []
    end
  end

  defp normalize_enum_language(module, language, languages) when is_binary(language) or is_atom(language) do
    language_string = to_string(language)

    Enum.find(languages, &(Atom.to_string(&1) == language_string)) ||
      invalid_language!(module, language, languages)
  end

  defp normalize_enum_language(module, language, languages), do: invalid_language!(module, language, languages)

  defp normalize_existing_language(_module, language) when is_atom(language), do: language

  defp normalize_existing_language(module, language) when is_binary(language) do
    String.to_existing_atom(language)
  rescue
    ArgumentError -> invalid_language!(module, language, [])
  end

  defp normalize_existing_language(module, language), do: invalid_language!(module, language, [])

  defp invalid_language!(module, language, []) do
    raise ArgumentError,
          "cannot generate identifier for #{inspect(module)} with invalid language #{inspect(language)}"
  end

  defp invalid_language!(module, language, languages) do
    raise ArgumentError,
          "cannot generate identifier for #{inspect(module)} with language #{inspect(language)}; " <>
            "expected one of #{inspect(languages)}"
  end

  defp get_ordered_image_assets(module) do
    image_assets = Enum.filter(Brando.Blueprint.Assets.__assets__(module), &(&1.type == :image))
    {content_images, meta_images} = Enum.split_with(image_assets, &(&1.name != :meta_image))

    content_images ++ meta_images
  end

  defp extract_updated_at(entry) do
    if Map.has_key?(entry, :updated_at) do
      Utils.ensure_utc(entry.updated_at)
    else
      nil
    end
  end

  defp extract_url(entry) do
    if function_exported?(entry.__struct__, :__absolute_url__, 1) do
      entry.__struct__.__absolute_url__(entry)
    else
      nil
    end
  end

  defp extract_external_url(entry) do
    if function_exported?(entry.__struct__, :__external_url__, 1) do
      entry.__struct__.__external_url__(entry)
    else
      nil
    end
  end
end
