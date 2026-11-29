defmodule Brando.JSONLD.Schema.PostalAddress do
  @moduledoc """
  PostalAddress schema
  """

  @derive Jason.Encoder
  defstruct "@type": "PostalAddress",
            addressCountry: nil,
            addressLocality: nil,
            addressRegion: nil,
            postalCode: nil,
            streetAddress: nil

  def build(organization) do
    %__MODULE__{
      addressCountry: present(organization, :country),
      addressLocality: present(organization, :city),
      addressRegion: present(organization, :region),
      postalCode: present(organization, :zipcode),
      streetAddress: build_street_adress(organization)
    }
  end

  defp present(organization, key) do
    value = Map.get(organization, key)
    if blank?(value), do: nil, else: value
  end

  defp build_street_adress(organization) do
    [:address, :address2, :address3]
    |> Enum.map(&present(organization, &1))
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> nil
      lines -> Enum.join(lines, ", ")
    end
  end

  defp blank?(value), do: is_nil(value) or (is_binary(value) and String.trim(value) == "")
end
