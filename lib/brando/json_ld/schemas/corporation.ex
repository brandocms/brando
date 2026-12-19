defmodule Brando.JSONLD.Schema.Corporation do
  @moduledoc """
  Corporation schema
  """

  alias Brando.JSONLD.Schema.{IdentitySchema, OrganizationFields}

  @derive Jason.Encoder
  defstruct OrganizationFields.fields(
              "Corporation",
              ~w(foundingDate areaServed knowsAbout numberOfEmployees tickerSymbol)a
            )

  def build(args), do: struct(__MODULE__, IdentitySchema.build_base(args))
end
