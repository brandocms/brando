defmodule Brando.Villain.StoredMedia do
  @moduledoc """
  The pictures, videos, files and linked entries that an editor's blocks show, as they are
  stored now.

  The editor draws its blocks for a save and for the live preview with what was loaded when
  the entry was opened. An alt text, a file put in place of another or a linked entry's title
  can have changed since then under the same id, and so can the pictures in a variable's
  gallery, which are written as the editor picks them.

  Which pictures a reference's gallery has is the editor's own until it is saved, and is
  left as it is.
  """
  import Ecto.Query, only: [from: 2]

  alias Brando.Assets.ProcessingStatus
  alias Brando.Content.Identifier
  alias Brando.Content.Var
  alias Brando.Files.File
  alias Brando.Forms.Form
  alias Brando.Galleries.Gallery
  alias Brando.Galleries.GalleryObject
  alias Brando.Images.Image
  alias Brando.Videos.Video

  @video [:thumbnail, :file]
  @read %{
    Image => [],
    Video => @video,
    File => [],
    Identifier => [],
    Form => [],
    Gallery => [gallery_objects: [:image, video: @video]]
  }
  @alone [Image, Video, File, Identifier, Form]

  @doc "`drawn`, blocks or the entry they are drawn with, with what is in them read again. What is gone is left."
  @spec read(term) :: term
  def read(drawn), do: draw(drawn, %{})

  @doc """
  As `read/1`, but what this process has read before is taken as it was then: for the block
  that the preview draws with each letter somebody types in it.
  """
  @spec known(term) :: term
  def known(drawn), do: draw(drawn, Process.get(__MODULE__, %{}))

  defp draw(drawn, known) do
    {_, keys} = walk(drawn, [], fn key, held, keys -> {held, [key | keys]} end)
    asked = Enum.reject(keys, &is_map_key(known, &1))
    found = asked |> Enum.group_by(&elem(&1, 0), &elem(&1, 1)) |> Enum.flat_map(&stored/1)
    known = known |> Map.merge(Map.new(asked, &{&1, nil})) |> Map.merge(Map.new(found))
    done = Map.reject(known, fn {_key, row} -> processing?(row) end)
    Process.put(__MODULE__, Map.merge(Process.get(__MODULE__, %{}), done))

    {drawn, nil} = walk(drawn, nil, fn key, held, nil -> {known[key] || held, nil} end)
    drawn
  end

  # It is another soon, and nobody tells of it here
  defp processing?(%Image{} = image), do: ProcessingStatus.processing?(:image, image)
  defp processing?(%Video{} = video), do: ProcessingStatus.processing?(:video, video)
  defp processing?(_row), do: false

  defp stored({schema, ids}) do
    query = from(row in schema, where: row.id in ^Enum.uniq(ids), preload: ^@read[schema])
    for row <- Brando.Repo.all(query), do: {{schema, row.id}, row}
  end

  defp walk(rows, acc, fun) when is_list(rows), do: Enum.map_reduce(rows, acc, &walk(&1, &2, fun))
  defp walk(%schema{id: id} = row, acc, fun) when schema in @alone and id != nil, do: fun.({schema, id}, row, acc)

  defp walk(%Var{gallery: %Gallery{id: id} = gallery} = var, acc, fun) when id != nil do
    {gallery, acc} = fun.({Gallery, id}, gallery, acc)
    {%{var | gallery: gallery}, acc}
  end

  # One that was just picked has its key alone
  defp walk(%GalleryObject{} = object, acc, fun) do
    for {name, schema} <- [image: Image, video: Video], id = Map.get(object, :"#{name}_id"), reduce: {object, acc} do
      {object, acc} ->
        {media, acc} = fun.({schema, id}, Map.fetch!(object, name), acc)
        {Map.put(object, name, media), acc}
    end
  end

  defp walk(%schema{} = row, acc, fun) do
    associations = if function_exported?(schema, :__schema__, 1), do: schema.__schema__(:associations), else: []

    for name <- associations, held = Map.get(row, name), reduce: {row, acc} do
      {row, acc} ->
        {held, acc} = walk(held, acc, fun)
        {Map.put(row, name, held), acc}
    end
  end

  defp walk(other, acc, _fun), do: {other, acc}
end
