defmodule Brando.Villain.Tags.Picture do
  @moduledoc """
  {% picture entry.cover {
    sizes: 'auto',
    lazyload: true,
    placeholder: 'dominant_color_faded',
    placeholder_opacity: 0.25,
    srcset: 'MyApp.Projects.Project:cover.default',
    prefix: '/media'
  } %}
  """
  @behaviour Liquex.Tag

  import Phoenix.Component

  alias Brando.Villain.InertLiquid
  alias Brando.Villain.LiquexParser.TagGrammar
  alias Brando.Villain.TemplateView

  # Read as typed and escaped where printed (`TemplateView.eval_typed/2`)
  @typed_options ~w(alt)
  # Printed as markup, so read as `{{ }}` reads them (`TemplateView.eval_markup/2`)
  @markup_options ~w(caption)

  @impl true
  def parse, do: TagGrammar.parse(:picture)

  @impl true
  def render([source: source], context), do: render([source: source, args: []], context)

  def render([source: source, args: args], context) do
    evaled_source = TemplateView.eval(source, context)

    evaled_args =
      Enum.map(args, fn arg ->
        {key, val} = eval_option(arg, context)
        {option_key(key), val}
      end)

    # The entry's language, so an image's text renders in it rather than in
    # whatever locale the renderer runs under (the admin's, on save).
    evaled_args = Keyword.put_new(evaled_args, :language, Liquex.Context.get(context, "language"))
    assigns = %{src: evaled_source, opts: evaled_args}

    comp = ~H"""
    <Brando.HTML.Images.picture src={@src} opts={@opts} />
    """

    # Texts an editor wrote about the media: text to the entry's final Liquid pass
    html = comp |> Phoenix.LiveViewTest.rendered_to_string() |> InertLiquid.encode()

    {[html], context}
  end

  # Named here because `Brando.HTML.Images`, the only other module with this
  # atom, may not be loaded when a node renders its first tag.
  defp option_key("placeholder_opacity"), do: :placeholder_opacity
  defp option_key(key), do: String.to_existing_atom(key)

  defp eval_option({:keyword, [key, _]} = arg, context) when key in @typed_options,
    do: TemplateView.eval_typed(arg, context)

  defp eval_option({:keyword, [key, _]} = arg, context) when key in @markup_options,
    do: TemplateView.eval_markup(arg, context)

  defp eval_option(arg, context), do: TemplateView.eval(arg, context)
end
