defmodule Brando.Sites.GlobalsTest do
  use ExUnit.Case, async: true
  use Brando.ConnCase
  use BrandoIntegration.TestCase

  alias Brando.Factory

  setup do
    preserve_cache(:globals)
    user = Factory.insert(:random_user)
    {:ok, %{user: user}}
  end

  # The factory numbers var keys from a sequence of the whole node, which
  # async tests share
  defp global_set_with_title(user) do
    vars = [Factory.build(:var_text, key: "title"), Factory.build(:var_text, key: "subtitle")]

    :global_set
    |> Factory.params_for(creator_id: user.id, vars: vars)
    |> Brando.Utils.map_from_struct()
  end

  test "get_global_path", %{user: user} do
    Brando.Sites.create_global_set(global_set_with_title(user), user)
    assert Brando.Cache.Globals.update({:ok, :dummy}) === {:ok, :dummy}
    assert Brando.Sites.get_global_path("non_existing") == {:error, {:global, :not_found}}

    {:ok, global} = Brando.Sites.get_global_path("en.system.title")
    assert global.key == "title"
  end

  test "get_global_path!", %{user: user} do
    Brando.Sites.create_global_set(global_set_with_title(user), user)

    assert Brando.Cache.Globals.update({:ok, :dummy}) === {:ok, :dummy}
    assert Brando.Sites.get_global_path!("non_existing") == ""

    global = Brando.Sites.get_global_path!("en.system.title")
    assert global.key == "title"
  end

  test "render_global", %{user: user} do
    {:ok, _} =
      Brando.Sites.create_global_set(
        %{
          label: "System",
          key: "system",
          language: "en",
          vars: [
            %{type: :text, label: "Title", key: "title", value: "Hello!"},
            %{type: :boolean, label: "Open", key: "open", value_boolean: true},
            %{type: :boolean, label: "Closed", key: "closed", value_boolean: false}
          ]
        },
        user
      )

    assert Brando.Sites.render_global("en", "system", "title") == "Hello!"
    assert Brando.Sites.render_global("en", "system", "open") == true
    assert Brando.Sites.render_global("en", "system", "closed") == false
    assert Brando.Sites.render_global("en", "system", "missing") == nil
    assert Brando.Sites.render_global("en", "missing", "title") == nil
  end

  test "get_global_set", %{user: user} do
    params =
      Factory.params_for(:global_set, creator_id: user.id) |> Brando.Utils.map_from_struct()

    {:ok, c1} = Brando.Sites.create_global_set(params, user)

    assert Brando.Sites.get_global_set(999_999_999) ==
             {:error, {:global_set, :not_found}}

    {:ok, c2} = Brando.Sites.get_global_set(c1.id)
    assert c2.id == c1.id
  end

  test "create_global_set", %{user: user} do
    {:ok, c1} =
      Brando.Sites.create_global_set(
        %{label: "System", key: "system", language: "en"},
        user
      )

    assert c1.label == "System"
  end

  test "update_global_set", %{user: user} do
    {:ok, c1} =
      Brando.Sites.create_global_set(
        %{label: "System", key: "system", language: "en"},
        user
      )

    assert c1.label == "System"
    {:ok, c2} = Brando.Sites.update_global_set(c1.id, %{label: "New"}, user)
    assert c2.label == "New"
    refute c1 == c2
  end
end
