defmodule Brando.Drafts.ParamsTest do
  use ExUnit.Case, async: true

  alias Brando.Blueprint.Sensitive
  alias Brando.Drafts.Params
  alias Ecto.Changeset

  defmodule Item do
    use Ecto.Schema
    @derive_inspect_for_redacted_fields false

    embedded_schema do
      field :caption, :string
      field :access_code, :string, redact: true
      field :body, :string
    end
  end

  defmodule Entry do
    use Ecto.Schema
    @derive_inspect_for_redacted_fields false

    embedded_schema do
      field :title, :string
      field :private_key, :string, redact: true
      field :current_password, :string
      field :password_confirmation, :string
      field :hashed_password, :string
      embeds_one :cover, Item
      embeds_many :items, Item
    end
  end

  # The fingerprint of an entry that was stored before pictures had names is of this
  test "a picture that is stored without a name is as it was before there was one" do
    snapshot = &Params.snapshot(%Brando.Galleries.GalleryObject{id: 1, uid: &1, image_id: 2})
    refute is_map_key(snapshot.(nil), "uid")
    assert snapshot.("one") == Map.put(snapshot.(nil), "uid", "one")
  end

  test "neither a cast secret nor a raw rejected one goes into a recovery copy" do
    entry = %Entry{private_key: "original", current_password: "original"}

    changeset =
      entry
      |> Changeset.cast(
        %{
          "private_key" => "changed",
          "title" => "Visible",
          "current_password" => "changed",
          "hashed_password" => "changed",
          "password_confirmation" => "changed"
        },
        Entry.__schema__(:fields) -- [:cover, :items]
      )
      |> Changeset.add_error(:private_key, "invalid")
      |> Changeset.add_error(:password_confirmation, "invalid")

    assert Params.snapshot(changeset) == %{"id" => nil, "title" => "Visible", "cover" => nil, "items" => []}
    refute Sensitive.safe?(changeset)
    refute Sensitive.safe?(%{"attributes" => [%{"new_password_confirmation" => "secret"}]})
  end

  test "nested cast errors retain ordinary input and omit rejected markup and redacted fields" do
    row =
      %Item{}
      |> Changeset.cast(%{"caption" => "Text", "access_code" => "secret", "body" => "<script>alert(1)</script>"}, [
        :access_code,
        :caption,
        :body
      ])
      |> Changeset.add_error(:access_code, "invalid")
      |> Brando.RichText.validate_fields([:body])

    cs = Changeset.put_embed(Changeset.change(%Entry{}), :items, [row])
    assert Params.snapshot(cs)["items"] == [%{"caption" => "Text", "id" => nil}]
    refute Sensitive.safe?([row])
  end

  test "schema metadata applies even to indexed raw rows without a child changeset" do
    row = %{"access_code" => "secret", "current_password" => "secret", "caption" => "Retain"}
    params = %{"cover" => row, "items" => %{"0" => row, "1" => row}}

    cs =
      %Entry{}
      |> Changeset.cast(params, [])
      |> Changeset.add_error(:cover, "invalid")
      |> Changeset.add_error(:items, "invalid")

    safe = %{"caption" => "Retain"}
    assert Params.preserve_invalid(%{}, cs) == %{"cover" => safe, "items" => %{"0" => safe, "1" => safe}}
    assert Params.preserve_invalid(%{}, %{cs | params: %{"items" => [row]}}) == %{"items" => [safe]}
  end
end
