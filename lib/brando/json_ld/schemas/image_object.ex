defmodule Brando.JSONLD.Schema.ImageObject do
  @moduledoc """
  ImageObject schema
  """

  import Brando.Utils, only: [media_url: 0, img_url: 3]

  @derive Jason.Encoder
  defstruct "@type": "ImageObject",
            height: nil,
            url: nil,
            width: nil

  def build(nil) do
    nil
  end

  # An image association the caller did not preload.
  def build(%Ecto.Association.NotLoaded{}), do: nil

  def build(image) do
    largest_size_url =
      image
      |> img_url(:largest, prefix: media_url())
      |> Brando.Meta.HTML.image_url()

    %__MODULE__{
      url: largest_size_url,
      height: image.height,
      width: image.width
    }
  end
end
