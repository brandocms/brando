defmodule BrandoAdmin.Components.Form.Input.OptionReadsTest do
  use ExUnit.Case, async: true

  alias Brando.Blueprint.Forms.SharedOptions
  alias BrandoAdmin.Components.Form.Input.OptionReads
  alias Phoenix.LiveView.Socket

  defmodule Trip do
    use Brando.Blueprint,
      application: "Brando",
      domain: "OptionReads",
      schema: "Trip",
      singular: "trip",
      plural: "trips",
      gettext_module: Brando.Gettext

    data_layer :embedded
    identifier false
    persist_identifier false

    attributes do
      attribute :title, :string
    end

    def plain(_, _), do: read()
    def named(_form, opts), do: read() ++ List.wrap(opts[:extra])
    def clauses(_form, extra: extra), do: [extra]
    def clauses(_form, _opts), do: read()
    def defaults(_form, _opts \\ []), do: read()

    def takes(form, _opts), do: [form]

    def binds(form, _opts),
      do: Keyword.values(binding())

    def guarded(form, _opts) when is_map(form), do: read()
    def matches(%{id: _}, _opts), do: read()
    def one_clause(_form, extra: extra), do: [extra]
    def one_clause(form, _opts), do: [form]
    def same(form, form), do: read()
    defdelegate delegated(form, opts), to: __MODULE__, as: :takes
    def three(_form, _opts, _more), do: read()
    def local, do: &private/2

    defp private(_form, _opts), do: read()

    defp read do
      send(self(), :read)
      [%{label: "One", value: 1}]
    end
  end

  test "an options function is shared when none of its clauses reads the form" do
    for fun <- [&Trip.plain/2, &Trip.named/2, &Trip.clauses/2, &Trip.defaults/2], do: assert(SharedOptions.shared?(fun))

    for fun <- [
          &Trip.takes/2,
          &Trip.binds/2,
          &Trip.guarded/2,
          &Trip.matches/2,
          &Trip.one_clause/2,
          &Trip.same/2,
          &Trip.delegated/2
        ],
        do: refute(SharedOptions.shared?(fun))
  end

  test "one that can't be looked into is not" do
    refute SharedOptions.shared?(Trip.local())
    refute SharedOptions.shared?(fn _form, _opts -> [] end)
    refute SharedOptions.shared?(&Enum.concat/2)
    refute SharedOptions.shared?(&Trip.defaults/1)
  end

  describe "a form's page" do
    setup do
      %{socket: OptionReads.attach(%Socket{transport_pid: self(), private: %{lifecycle: %Phoenix.LiveView.Lifecycle{}}})}
    end

    defp read(fun, form \\ :form, opts \\ [], as \\ :select), do: OptionReads.read(fun, form, opts, as, & &1)

    defp times(count \\ 0) do
      receive do
        :read -> times(count + 1)
      after
        0 -> count
      end
    end

    test "reads the same options once until it has handled what was waiting", %{socket: socket} do
      list = read(&Trip.plain/2)
      assert read(&Trip.plain/2, :other_form) == list
      assert times() == 1

      assert_received {OptionReads, :forget} = message
      refute_received {OptionReads, :forget}
      [%{function: handle}] = socket.private.lifecycle.handle_info
      assert {:halt, _} = handle.(message, socket)
      read(&Trip.plain/2)
      assert times() == 1
    end

    test "tells functions, their options and who shows them apart" do
      assert read(&Trip.named/2, :form, extra: "a") != read(&Trip.named/2, :form, extra: "b")
      read(&Trip.named/2, :form, [extra: "a"], :multi_select)
      read(&Trip.plain/2)
      assert times() == 4
    end

    test "gives each form its own when the function takes it" do
      assert read(&Trip.takes/2, :one) == [:one]
      assert read(&Trip.takes/2, :two) == [:two]
    end

    test "reads again what it was told to forget" do
      read(&Trip.plain/2)
      OptionReads.forget()
      read(&Trip.plain/2)
      assert times() == 2
    end
  end

  test "another page reads for each input" do
    for _ <- 1..2, do: OptionReads.read(&Trip.plain/2, :form, [], :select, & &1)
    OptionReads.forget()
    assert_received :read
    assert_received :read
    refute_received {OptionReads, :forget}
  end
end
