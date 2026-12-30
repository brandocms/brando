defmodule Brando.Authorization.CatalogKeysTest do
  # The catalogue keeps which schema has which key, and reads it again when the code changes.
  # Not async: sets `:otp_app` for the node and compiles modules of its application
  use Brando.ConnCase, async: false

  alias Brando.Authorization.Catalog
  alias Brando.Test.Users

  @site :catalog_keys_test_site
  @first __MODULE__.First
  @second __MODULE__.Second

  defp compile!(module, key) do
    :code.purge(module)
    :code.delete(module)

    Code.compile_quoted(
      quote do
        defmodule unquote(module) do
          use Brando.Blueprint,
            application: "Brando",
            domain: "CatalogKeysTest",
            schema: unquote(module |> Module.split() |> List.last()),
            singular: "thing",
            plural: "things",
            gettext_module: Brando.Gettext

          table "pages"
          authorization(key: unquote(key), actions: [:read])

          attributes do
            attribute :title, :string
          end
        end
      end
    )
  end

  defp load_site!(modules) do
    :application.unload(@site)
    spec = [description: ~c"test site", vsn: ~c"0.0.0", modules: modules, registered: [], applications: []]
    :ok = :application.load({:application, @site, spec})
  end

  test "two schemas with one key are refused as soon as the code has them" do
    on_exit(fn ->
      :application.unload(@site)

      for module <- [@first, @second] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    put_test_env(:otp_app, @site)
    compile!(@first, "example.things")

    # The site has both modules, and the second is no Blueprint yet
    Code.compile_quoted(quote(do: defmodule(unquote(@second), do: nil)))
    load_site!([@first, @second])
    assert %{key: "example.things.read"} = Catalog.get(:read, @first)
    compile!(@second, "example.things")

    assert_raise ArgumentError, ~r/duplicate authorization key "example.things.read"/, fn ->
      Catalog.get(:read, @first)
    end

    load_site!([@first])
    assert %{key: "example.things.read"} = Catalog.get(:read, @first)

    load_site!([@first, @second])

    assert_raise ArgumentError, ~r/duplicate authorization key "example.things.read"/, fn ->
      Catalog.get(:read, @first)
    end

    compile!(@second, "example.others")
    assert %{key: "example.things.read"} = Catalog.get(:read, @first)
    assert %{key: "example.others.read"} = Catalog.get(:read, @second)

    compile!(@first, "example.others")

    assert_raise ArgumentError, ~r/duplicate authorization key "example.others.read"/, fn ->
      Catalog.get(:read, @first)
    end
  end

  test "the admin menu doesn't read every schema's key again for each of its items" do
    put_test_env(:authorization_mode, :groups)
    put_test_env(:tenancy_mode, :none)
    user = Users.insert_user(role: :superuser)
    menu = BrandoAdmin.Menu.get_menu(user)
    assert [_ | _] = menu

    session = :trace.session_create(__MODULE__, self(), [])
    counted = for function <- [get: 2, schemas: 0], do: Tuple.insert_at(function, 0, Catalog)
    for function <- counted, do: 1 = :trace.function(session, function, true, [:call_count])
    assert BrandoAdmin.Menu.get_menu(user) == menu
    [checks, reads] = for function <- counted, do: session |> :trace.info(function, :call_count) |> elem(1)
    :trace.session_destroy(session)

    assert checks > 20
    assert reads == 0
  end
end
