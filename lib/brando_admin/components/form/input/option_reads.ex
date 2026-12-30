defmodule BrandoAdmin.Components.Form.Input.OptionReads do
  @moduledoc """
  Options read once for all the inputs of a page that have the same ones.

  Every row of a list has its own selects, and they ask for their options one
  by one: when the page opens, and when something they pick from is saved. An options
  function that doesn't take the form
  (`Brando.Blueprint.Forms.SharedOptions`) has one answer for all of them, so the
  first to ask reads it and the others get that same list.

  It is kept for the messages the page had waiting at the first read, such as the
  rest of the rows to refresh, and not beyond: `forget/0` drops it before anything
  that has to be read anew. A page that doesn't start this, which would
  have nothing to tell it when to forget, reads for each input.
  """

  import Phoenix.LiveView, only: [attach_hook: 4, connected?: 1]

  alias Brando.Blueprint.Forms.SharedOptions

  @doc "Shares the reads of a form LiveView (`BrandoAdmin.LiveView.Form.Hooks`)."
  def attach(socket) do
    if connected?(socket), do: Process.put(__MODULE__, %{})
    attach_hook(socket, :b_form_option_reads, :handle_info, &handle_info/2)
  end

  @doc """
  What `read` makes of the options `fun` gives `form` and `opts`. `as` tells apart
  what different inputs make of them.
  """
  def read(fun, form, opts, as, read) do
    reads = Process.get(__MODULE__)
    key = {as, fun, opts}

    cond do
      is_nil(reads) or not SharedOptions.shared?(fun) -> read.(fun.(form, opts))
      is_map_key(reads, key) -> reads[key]
      true -> remember(key, read.(fun.(form, opts)))
    end
  end

  @doc "The next input to ask reads its options."
  def forget, do: if(Process.get(__MODULE__), do: Process.put(__MODULE__, %{}))

  # Behind what is waiting now
  defp remember(key, options) do
    reads = Process.get(__MODULE__)
    if reads == %{}, do: send(self(), {__MODULE__, :forget})
    Process.put(__MODULE__, Map.put(reads, key, options))
    options
  end

  defp handle_info({__MODULE__, :forget}, socket) do
    forget()
    {:halt, socket}
  end

  defp handle_info(_message, socket), do: {:cont, socket}
end
