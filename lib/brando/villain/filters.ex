defmodule Brando.Villain.Filters do
  @moduledoc """
  Contains all the basic filters for Liquid
  """

  use Phoenix.Component
  alias Brando.Content.Identifier
  alias Brando.Content.Var
  alias Brando.Utils
  alias Brando.Villain.InertLiquid
  alias Brando.Villain.TemplateView
  alias Liquex.Context

  @type filter_t :: {:filter, [...]}
  @callback apply(any, filter_t, map) :: any

  defmacro __using__(_) do
    quote do
      @behaviour Brando.Villain.Filters

      @spec apply(any, Brando.Villain.Filters.filter_t(), map) :: any
      @impl Brando.Villain.Filters
      def apply(value, filter, context), do: Brando.Villain.Filters.apply(__MODULE__, value, filter, context)
    end
  end

  @spec filter_name(filter_t) :: String.t()
  def filter_name({:filter, [filter_name | _]}), do: filter_name

  # A filter is given the value in a view, and its result goes back in one of the
  # same mode: text read from entry data stays text through a filter. A project's
  # filter that makes markup returns `{:safe, html}`. Text from any filter starts
  # no Liquid in the final pass (`Brando.Villain.TemplateView.filter_result/4`).
  def apply(mod \\ __MODULE__, value, {:filter, [function, {:arguments, arguments}]}, context) do
    func = String.to_existing_atom(function)

    function_args =
      arguments
      |> Enum.map(fn arg -> Liquex.Argument.eval(arg, context) |> elem(0) end)
      |> merge_keywords()

    mod =
      if mod != __MODULE__ and Kernel.function_exported?(mod, func, length(function_args) + 2) do
        mod
      else
        __MODULE__
      end

    case {mod, func, function_args} do
      # Each field as the template reads it: a rich-text field as markup
      {__MODULE__, :map, [key]} when is_list(value) ->
        value |> TemplateView.map(key, context) |> TemplateView.filter_result(:map, nil, context)

      # A map's pairs as a loop reads them: none hidden from the template
      {__MODULE__, :size, []} when is_struct(value, TemplateView) ->
        TemplateView.pair_count(value) || size(TemplateView.unwrap(value), context)

      _ ->
        view_mode = TemplateView.view_mode([value | function_args])
        args = [TemplateView.unwrap(value) | TemplateView.unwrap(function_args)] ++ [context]

        result = mod |> Kernel.apply(func, args) |> decoded_as_read(func, args, context)

        result
        |> TemplateView.filter_result(func, view_mode, context)
        |> TemplateView.keep_rich_rows([value | function_args])
        |> keep_rich_text(result, args)
    end
  rescue
    # credo:disable-for-next-line
    ArgumentError -> raise Liquex.Error, "Invalid filter #{function}"
  end

  # Decoding can make markup of what an editor typed (`%3Cimg`): rich text is
  # sanitized again, as it is when read, and other text escaped, as a plain
  # field is when read
  defp decoded_as_read(result, :url_decode, args, context), do: TemplateView.decoded_as_read(result, args, context)
  defp decoded_as_read(result, _func, _args, _context), do: result

  # Text from text read as rich text is too (`TemplateView.read_as_rich_text/1`),
  # except markup a project's filter returned as `{:safe, html}`
  defp keep_rich_text(filtered, {:safe, _html}, _args), do: filtered
  defp keep_rich_text(filtered, _result, args), do: TemplateView.keep_rich_text(filtered, args)

  # Merges the tuples at the end of the argument list into a keyword list, but with string keys
  #     value, size, {"crop", direction}, {"filter", filter}
  # becomes
  #     value, size, [{"crop", direction}, {"filter", filter}]
  defp merge_keywords(arguments) do
    {keywords, rest} =
      arguments
      |> Enum.reverse()
      |> Enum.split_while(&is_tuple/1)

    case_result =
      case keywords do
        [] -> rest
        _ -> [Enum.reverse(keywords) | rest]
      end

    Enum.reverse(case_result)
  end

  @doc """
  Returns the absolute value of `value`.

  ## Examples

      iex> Brando.Villain.Filters.abs(-1, %{})
      1

      iex> Brando.Villain.Filters.abs(1, %{})
      1

      iex> Brando.Villain.Filters.abs("-1.1", %{})
      1.1

      iex> Brando.Villain.Filters.abs("-2abc", %{})
      2.0
  """
  @spec abs(String.t() | number, any) :: number
  def abs(value, _) when is_binary(value) do
    {float, _} = Float.parse(value)
    abs(float)
  end

  def abs(value, _), do: abs(value)

  @doc """
  Appends `text` to the end of `value`

  ## Examples

      iex> Brando.Villain.Filters.append("myfile", ".html", %{})
      "myfile.html"
  """
  @spec append(String.t(), String.t(), map()) :: String.t()
  def append(value, text, _), do: to_string(value) <> to_string(text)

  @doc """
  Sets a minimum value

  ## Examples

      iex> Brando.Villain.Filters.at_least(3, 5, %{})
      5

      iex> Brando.Villain.Filters.at_least(5, 3, %{})
      5
  """
  @spec at_least(number, number, map()) :: number
  def at_least(value, min, _) when value > min, do: value
  def at_least(_value, min, _), do: min

  @doc """
  Sets a maximum value

  ## Examples

      iex> Brando.Villain.Filters.at_most(4, 5, %{})
      4

      iex> Brando.Villain.Filters.at_most(4, 3, %{})
      3
  """
  @spec at_most(number, number, map()) :: number
  def at_most(value, max, _) when value < max, do: value
  def at_most(_value, max, _), do: max

  @doc """
  Capitalizes a string

  ## Examples

      iex> Brando.Villain.Filters.capitalize("title", %{})
      "Title"

      iex> Brando.Villain.Filters.capitalize("my great title", %{})
      "My great title"
  """
  @spec capitalize(String.t(), map()) :: String.t()
  def capitalize(value, _), do: String.capitalize(to_string(value))

  @doc """
  Rounds `value` up to the nearest whole number. Liquid tries to convert the input to a number before the filter is applied.

  ## Examples

      iex> Brando.Villain.Filters.ceil(1.2, %{})
      2

      iex> Brando.Villain.Filters.ceil(2.0, %{})
      2

      iex> Brando.Villain.Filters.ceil(183.357, %{})
      184

      iex> Brando.Villain.Filters.ceil("3.5", %{})
      4

      iex> Brando.Villain.Filters.ceil("4.6abc", %{})
      5
  """
  @spec ceil(number | String.t(), map()) :: number
  def ceil(value, _) when is_binary(value) do
    {num, _} = Float.parse(value)
    num |> Float.ceil() |> trunc()
  end

  def ceil(value, _), do: value |> Float.ceil() |> trunc()

  @doc """
  Removes any nil values from an array.

  ## Examples

      iex> Brando.Villain.Filters.compact([1, 2, nil, 3], %{})
      [1,2,3]

      iex> Brando.Villain.Filters.compact([1, 2, 3], %{})
      [1,2,3]
  """
  @spec compact([any] | nil, map()) :: [any]
  def compact(nil, _), do: []
  def compact(value, _) when is_list(value), do: Enum.reject(value, &is_nil/1)

  @doc """
  Concatenates (joins together) multiple arrays. The resulting array contains all the items

  ## Examples

      iex> Brando.Villain.Filters.concat([1,2], [3,4], %{})
      [1,2,3,4]
  """
  def concat(nil, other, context), do: concat([], other, context)
  def concat(value, nil, context), do: concat(value, [], context)
  def concat(value, other, _) when is_list(value) and is_list(other), do: value ++ other

  @doc """
  Allows you to specify a fallback in case a value doesn’t exist. default will show its value
  if the left side is nil, false, or empty.

  ## Examples

      iex> Brando.Villain.Filters.default("1.99", "2.99", %{})
      "1.99"

      iex> Brando.Villain.Filters.default("", "2.99", %{})
      "2.99"
  """
  def default(value, def_value, _) when value in [nil, "", false, []], do: def_value
  def default(value, _, _), do: value

  @doc """
  Divides a number by another number.

  ## Examples

  The result is rounded down to the nearest integer (that is, the floor) if the divisor is an integer.

      iex> Brando.Villain.Filters.divided_by(16, 4, %{})
      4

      iex> Brando.Villain.Filters.divided_by(5, 3, %{})
      1

      iex> Brando.Villain.Filters.divided_by(20, 7.0, %{})
      2.857142857142857
  """
  def divided_by(value, divisor, _) when is_integer(divisor), do: trunc(value / divisor)
  def divided_by(value, divisor, _), do: value / divisor

  @doc """
  Makes each character in a string lowercase. It has no effect on strings
  which are already all lowercase.

  ## Examples

      iex> Brando.Villain.Filters.downcase("Parker Moore", %{})
      "parker moore"

      iex> Brando.Villain.Filters.downcase("apple", %{})
      "apple"
  """
  def downcase(nil, _), do: nil
  def downcase(value, _), do: String.downcase(to_string(value))

  @doc """
  HTML-escapes a string: `"`, `'`, `&`, `<` and `>` become character
  references. It doesn’t change strings that don’t have anything to escape.

  Character references already in the string are not escaped again, as with
  `escape_once`: `string` and `text` vars reach Liquid escaped, and a template
  that escapes one again prints it as typed.

  ## Examples

      iex> Brando.Villain.Filters.escape("Have you read 'James & the Giant Peach'?", %{})
      "Have you read &#39;James &amp; the Giant Peach&#39;?"

      iex> Brando.Villain.Filters.escape("Have you read &#39;James &amp; the Giant Peach&#39;?", %{})
      "Have you read &#39;James &amp; the Giant Peach&#39;?"

      iex> Brando.Villain.Filters.escape("Tetsuro Takara", %{})
      "Tetsuro Takara"
  """
  def escape(value, ctx), do: escape_once(value, ctx)

  @doc """
  Escapes a string by replacing characters with escape sequences (so that the string can
  be used in a URL, for example). It doesn’t change strings that don’t have anything to
  escape.

  ## Examples

      iex> Brando.Villain.Filters.escape_once("1 &lt; 2 &amp; 3", %{})
      "1 &lt; 2 &amp; 3"
  """
  # Braces are encoded too, so the entry's final Liquid pass prints them as
  # text (`Brando.Villain.InertLiquid`): an escaped value is text.
  def escape_once(value, _),
    do: value |> to_string() |> HtmlEntities.decode() |> HtmlEntities.encode() |> Brando.Villain.InertLiquid.encode()

  @doc """
  Returns the first item of an array.

  ## Examples

      iex> Brando.Villain.Filters.first([1, 2, 3], %{})
      1

      iex> Brando.Villain.Filters.first([], %{})
      nil
  """
  def first(nil, _), do: nil
  def first([], _), do: nil
  def first([f | _], _), do: f

  @doc """
  Rounds the input down to the nearest whole number. Liquid tries to convert the input to a
  number before the filter is applied.

  ## Examples

      iex> Brando.Villain.Filters.floor(1.2, %{})
      1

      iex> Brando.Villain.Filters.floor(2.0, %{})
      2
  """
  def floor(value, _), do: Kernel.trunc(value)

  @doc """
  Combines the items in `values` into a single string using `joiner` as a separator.

  ## Examples

      iex> Brando.Villain.Filters.join(~w(John Paul George Ringo), " and ", %{})
      "John and Paul and George and Ringo"
  """
  def join(nil, _joiner, _), do: ""
  def join(values, joiner, _), do: Enum.join(values, joiner)

  @doc """
  Returns the last item of `arr`.

  ## Examples

      iex> Brando.Villain.Filters.last([1, 2, 3], %{})
      3

      iex> Brando.Villain.Filters.first([], %{})
      nil
  """
  @spec last(list | nil, Liquex.Context.t()) :: any
  def last(nil, _), do: nil
  def last(arr, context), do: arr |> Enum.reverse() |> first(context)

  @doc """
  Removes all whitespace (tabs, spaces, and newlines) from the left side of a string.
  It does not affect spaces between words.

  ## Examples

      iex> Brando.Villain.Filters.lstrip("          So much room for activities!          ", %{})
      "So much room for activities!          "
  """
  @spec lstrip(String.t(), Context.t()) :: String.t()
  def lstrip(value, _), do: value |> to_string() |> String.trim_leading()

  @doc """
  Creates an array (`arr`) of values by extracting the values of a named property from another object (`key`).

  ## Examples

      iex> Brando.Villain.Filters.map([%{"a" => 1}, %{"a" => 2, "b" => 1}], "a", %{})
      [1, 2]
  """
  @spec map([any] | nil, term, Context.t()) :: [any]
  def map(nil, _key, _), do: []
  def map(arr, key, _), do: Enum.map(arr, &Liquex.Indifferent.get(&1, key, nil))

  @doc """
  Subtracts a number from another number.

  ## Examples

      iex> Brando.Villain.Filters.minus(4, 2, %{})
      2

      iex> Brando.Villain.Filters.minus(183.357, 12, %{})
      171.357
  """
  @spec minus(number, number, Context.t()) :: number
  def minus(left, right, _), do: left - right

  @doc """
  Returns the remainder of a division operation.

  ## Examples

      iex> Brando.Villain.Filters.modulo(3, 2, %{})
      1

      iex> Brando.Villain.Filters.modulo(183.357, 12, %{})
      3.357
  """
  @spec modulo(number, number, Context.t()) :: number
  def modulo(left, right, _) when is_float(left) or is_float(right), do: left |> :math.fmod(right) |> Float.round(5)

  def modulo(left, right, _), do: rem(left, right)

  @doc """
  Replaces every newline (\n) in a string with an HTML line break (<br />).

  ## Examples

      iex> Brando.Villain.Filters.newline_to_br("\\nHello\\nthere\\n", %{})
      "<br />\\nHello<br />\\nthere<br />\\n"
  """
  @spec newline_to_br(String.t(), Context.t()) :: String.t()
  def newline_to_br(value, _), do: String.replace(to_string(value), "\n", "<br />\n")

  def nl2br(value, ctx), do: newline_to_br(value, ctx)

  @doc """
  Partition list into `size`

  ## Examples

      iex> Brando.Villain.Filters.partition(["a", "b", "c", "d", "e"], 3, %{})
      [["a", "b", "c"], ["d", "e"]]
  """
  def partition(nil, _size, _ctx), do: []

  def partition(arr, size, _ctx) when is_list(arr) do
    Enum.chunk_every(arr, size)
  end

  @doc """
  Adds a number to another number.

  ## Examples

      iex> Brando.Villain.Filters.plus(4, 2, %{})
      6

      iex> Brando.Villain.Filters.plus(183.357, 12, %{})
      195.357
  """
  def plus(left, right, _), do: left + right

  @doc """
  Adds the specified string to the beginning of another string.

  ## Examples

      iex> Brando.Villain.Filters.prepend("apples, oranges, and bananas", "Some fruit: ", %{})
      "Some fruit: apples, oranges, and bananas"

      iex> Brando.Villain.Filters.prepend("/index.html", "example.com", %{})
      "example.com/index.html"
  """
  def prepend(value, prepender, _), do: to_string(prepender) <> to_string(value)

  @doc """
  Removes every occurrence of the specified substring from a string.

  ## Examples

      iex> Brando.Villain.Filters.remove("I strained to see the train through the rain", "rain", %{})
      "I sted to see the t through the "
  """
  def remove(value, original, context), do: replace(value, original, "", context)

  @doc """
  Removes every occurrence of the specified substring from a string.

  ## Examples

      iex> Brando.Villain.Filters.remove_first("I strained to see the train through the rain", "rain", %{})
      "I sted to see the train through the rain"
  """
  def remove_first(value, original, context), do: replace_first(value, original, "", context)

  @doc """
  Replaces every occurrence of the first argument in a string with the second argument.

  ## Examples

      iex> Brando.Villain.Filters.replace("Take my protein pills and put my helmet on", "my", "your", %{})
      "Take your protein pills and put your helmet on"
  """
  def replace(value, original, replacement, _),
    do: String.replace(to_string(value), patterns(original), to_string(replacement))

  @doc """
  Replaces only the first occurrence of the first argument in a string with the second argument.

  ## Examples

      iex> Brando.Villain.Filters.replace_first("Take my protein pills and put my helmet on", "my", "your", %{})
      "Take your protein pills and put my helmet on"
  """
  def replace_first(value, original, replacement, _),
    do: String.replace(to_string(value), patterns(original), to_string(replacement), global: false)

  # A filter's text has its Liquid delimiters encoded, and a view's every brace
  # (`Brando.Villain.TemplateView.filter_result/4`): a placeholder such as
  # `{{name}}` is found in what an earlier filter gave as well.
  defp patterns(original) do
    original = to_string(original)

    if String.contains?(original, ["{", "}"]),
      do: Enum.uniq([original, InertLiquid.encode_delimiters(original), InertLiquid.encode_all(original)]),
      else: original
  end

  @doc """
  Reverses the order of the items in an array. reverse cannot reverse a string.

  ## Examples

      iex> Brando.Villain.Filters.reverse(~w(apples oranges peaches plums), %{})
      ["plums", "peaches", "oranges", "apples"]
  """
  def reverse(nil, _), do: []
  def reverse(arr, _) when is_list(arr), do: Enum.reverse(arr)

  @doc """
  Rounds a number to the nearest integer or, if a number is passed as an argument, to that number of decimal places.

  ## Examples

      iex> Brando.Villain.Filters.round(1, %{})
      1

      iex> Brando.Villain.Filters.round(1.2, %{})
      1

      iex> Brando.Villain.Filters.round(2.7, %{})
      3

      iex> Brando.Villain.Filters.round(183.357, 2, %{})
      183.36
  """
  def round(value, precision \\ 0, context)
  def round(value, _, _) when is_integer(value), do: value
  def round(value, 0, _), do: value |> Float.round() |> trunc()
  def round(value, precision, _), do: Float.round(value, precision)

  @doc """
  Removes all whitespace (tabs, spaces, and newlines) from the right side of a string.
  It does not affect spaces between words.

  ## Examples

      iex> Brando.Villain.Filters.rstrip("          So much room for activities!          ", %{})
      "          So much room for activities!"
  """
  def rstrip(value, _), do: value |> to_string() |> String.trim_trailing()

  @doc """
  Returns the number of characters in a string or the number of items in an array.
  A map has the number of its pairs, those a template can read, and a record
  or any other value without text 0, as in Liquid.

  ## Examples

      iex> Brando.Villain.Filters.size("Ground control to Major Tom.", %{})
      28

      iex> Brando.Villain.Filters.size(~w(apples oranges peaches plums), %{})
      4

      iex> Brando.Villain.Filters.size(%{"a" => 1}, %{})
      1
  """
  def size(value, _) when is_list(value), do: length(value)
  def size(value, _) when is_map(value) and not is_struct(value), do: map_size(value)

  def size(value, _) do
    if String.Chars.impl_for(value),
      do: with_braces_as_characters(to_string(value), &String.length/1),
      else: 0
  end

  @doc """
  Returns a substring of 1 character beginning at the index specified by the
  first argument. An optional second argument specifies the length of the
  substring to be returned.

  ## Examples

      iex> Brando.Villain.Filters.slice("Liquid", 0, %{})
      "L"

      iex> Brando.Villain.Filters.slice("Liquid", 2, %{})
      "q"

      iex> Brando.Villain.Filters.slice("Liquid", 2, 5, %{})
      "quid"

  If the first argument is a negative number, the indices are counted from
  the end of the string:

  ## Examples

      iex> Brando.Villain.Filters.slice("Liquid", -3, 2, %{})
      "ui"
  """
  def slice(value, start, length \\ 1, _), do: String.slice(to_string(value), start, length)

  @doc """
  Sorts items in an array in case-sensitive order.

  ## Examples

      iex> Brando.Villain.Filters.sort(["zebra", "octopus", "giraffe", "Sally Snake"], %{})
      ["Sally Snake", "giraffe", "octopus", "zebra"]

  A list that is nil sorts as an empty list, as in Liquid: a ref or field with
  nothing in it is content, not a broken template.

      iex> Brando.Villain.Filters.sort(nil, %{})
      []
  """
  def sort(nil, _), do: []
  def sort(list, _), do: Liquex.Collection.sort(list)

  def sort(nil, _field_name, _), do: []
  def sort(list, field_name, _), do: Liquex.Collection.sort(list, field_name)

  @doc """
  Extracts gallery_objects from a gallery ref

  ## Examples

      {% assign gallery_objects = refs.my_gallery|gallery %}
      {% for gallery_object in gallery_objects %}
        {{ gallery_object.image.url }}
      {% endfor %}
  """
  def gallery(nil, _), do: []
  def gallery(%{gallery: nil}, _), do: []
  def gallery(%{gallery: %{gallery_objects: gallery_objects}}, _) when is_list(gallery_objects), do: gallery_objects
  def gallery(%{gallery: %{gallery_objects: nil}}, _), do: []
  def gallery(_, _), do: []

  @doc """
  Sorts items in an array in case-insensitive order.

  ## Examples

      iex> Brando.Villain.Filters.sort_natural(["zebra", "octopus", "giraffe", "Sally Snake"], %{})
      ["giraffe", "octopus", "Sally Snake", "zebra"]

  A list that is nil sorts as an empty list, as in Liquid.
  """
  def sort_natural(nil, _), do: []
  def sort_natural(list, _), do: Liquex.Collection.sort_case_insensitive(list)

  def sort_natural(nil, _field_name, _), do: []
  def sort_natural(list, field_name, _), do: Liquex.Collection.sort_case_insensitive(list, field_name)

  @doc """
  Divides a string into an array using the argument as a separator. split is
  commonly used to convert comma-separated items from a string to an array.

  ## Examples

      iex> Brando.Villain.Filters.split("John, Paul, George, Ringo", ", ", %{})
      ["John", "Paul", "George", "Ringo"]
  """
  def split(value, separator, _), do: String.split(to_string(value), to_string(separator))

  @doc """
  Removes all whitespace (tabs, spaces, and newlines) from both the left and
  right side of a string. It does not affect spaces between words.

  ## Examples

      iex> Brando.Villain.Filters.strip("          So much room for activities!          ", %{})
      "So much room for activities!"
  """
  def strip(value, _), do: String.trim(to_string(value))

  @doc """
  Removes any HTML tags from a string.

  ## Examples

      iex> Brando.Villain.Filters.strip_html("Have <em>you</em> read <strong>Ulysses</strong>?", %{})
      "Have you read Ulysses?"
  """
  def strip_html(value, context) do
    value = to_string(value)

    # Text read from entry data has no tag left but its escaped ones, which are
    # what it stands for. Markup's entities are its text.
    text =
      if(String.contains?(value, "<"), do: value, else: HtmlEntities.decode(value))
      |> HtmlSanitizeEx.strip_tags()

    # A Markdown template prints text as typed
    if Brando.Villain.Markdown.template_context?(context), do: HtmlEntities.decode(text), else: encode_quotes(text)
  end

  # The result can go in an attribute: a quote the text held stays encoded
  defp encode_quotes(text) do
    String.replace(text, ["\"", "'"], fn quote -> if quote == "\"", do: "&quot;", else: "&#39;" end)
  end

  @doc """
  Removes any newline characters (line breaks) from a string.

  ## Examples

      iex> Brando.Villain.Filters.strip_newlines("Hello\\nthere", %{})
      "Hellothere"
  """
  def strip_newlines(value, _) do
    value
    |> to_string()
    |> String.replace("\r", "")
    |> String.replace("\n", "")
  end

  @doc """
  Multiplies a number by another number.

  ## Examples

      iex> Brando.Villain.Filters.times(3, 4, %{})
      12

      iex> Brando.Villain.Filters.times(24, 7, %{})
      168

      iex> Brando.Villain.Filters.times(183.357, 12, %{})
      2200.284
  """
  def times(value, divisor, _), do: value * divisor

  @doc """
  Shortens a string down to the number of characters passed as an argument. If
  the specified number of characters is less than the length of the string, an
  ellipsis (…) is appended to the string and is included in the character
  count.

  ## Examples

      iex> Brando.Villain.Filters.truncate("Ground control to Major Tom.", 20, %{})
      "Ground control to..."

      iex> Brando.Villain.Filters.truncate("Ground control to Major Tom.", 25, ", and so on", %{})
      "Ground control, and so on"

      iex> Brando.Villain.Filters.truncate("Ground control to Major Tom.", 20, "", %{})
      "Ground control to Ma"

      iex> Brando.Villain.Filters.truncate("hello", 0, %{})
      "..."
  """
  def truncate(value, length, ellipsis \\ "...", _) do
    value
    |> to_string()
    |> with_braces_as_characters(&truncate_text(&1, length, ellipsis))
  end

  defp truncate_text(value, length, ellipsis) do
    cond do
      String.length(value) <= length ->
        value

      length - String.length(ellipsis) <= 0 ->
        ellipsis

      true ->
        value
        |> String.slice(0, length - String.length(ellipsis))
        |> String.replace(~r/&(?:#\d*|a|am|amp|l|lt|g|gt|q|qu|quo|quot)?$/, "")
        |> Kernel.<>(ellipsis)
    end
  end

  # A brace as a character reference (`Brando.Villain.InertLiquid`) is one
  # character of the text: `fun` reads each as a character of its own, which a
  # text it returns has as the reference again.
  @open_brace_mark "\uE000"
  @close_brace_mark "\uE001"

  defp with_braces_as_characters(text, fun) do
    if String.contains?(text, ["&#123;", "&#125;"]) and not String.contains?(text, [@open_brace_mark, @close_brace_mark]) do
      text
      |> String.replace(["&#123;", "&#125;"], &if(&1 == "&#123;", do: @open_brace_mark, else: @close_brace_mark))
      |> fun.()
      |> brace_references()
    else
      fun.(text)
    end
  end

  defp brace_references(text) when is_binary(text),
    do:
      String.replace(
        text,
        [@open_brace_mark, @close_brace_mark],
        &if(&1 == @open_brace_mark, do: "&#123;", else: "&#125;")
      )

  defp brace_references(result), do: result

  @doc """
  Shortens a string down to the number of characters passed as an argument. If
  the specified number of characters is less than the length of the string, an
  ellipsis (…) is appended to the string and is included in the character
  count.

  ## Examples

      iex> Brando.Villain.Filters.truncatewords("Ground control to Major Tom.", 3, %{})
      "Ground control to..."

      iex> Brando.Villain.Filters.truncatewords("Ground control to Major Tom.", 3, "--", %{})
      "Ground control to--"

      iex> Brando.Villain.Filters.truncatewords("Ground control to Major Tom.", 3, "", %{})
      "Ground control to"
  """
  def truncatewords(value, length, ellipsis \\ "...", _) do
    value = to_string(value)
    words = String.split(value)

    if length(words) <= length do
      value
    else
      sentence =
        words
        |> Enum.take(length)
        |> Enum.join(" ")

      sentence <> ellipsis
    end
  end

  @doc """
  Removes any duplicate elements in an array.

  ## Examples

      iex> Brando.Villain.Filters.uniq(~w(ants bugs bees bugs ants), %{})
      ["ants", "bugs", "bees"]
  """
  def uniq(nil, _), do: []
  def uniq(list, _), do: Enum.uniq(list)

  @doc """
  Makes each character in a string uppercase. It has no effect on strings
  which are already all uppercase.

  ## Examples

      iex> Brando.Villain.Filters.upcase("Parker Moore", %{})
      "PARKER MOORE"

      iex> Brando.Villain.Filters.upcase("APPLE", %{})
      "APPLE"
  """
  def upcase(value, _), do: String.upcase(to_string(value))

  @doc """
  Decodes a string that has been encoded as a URL or by url_encode/2: `+`
  is a space and `%` with two hex digits the byte they give. A `%` that is
  not followed by two hex digits stays as typed, and so does an escape that
  does not decode to a whole UTF-8 character with the escapes after it.

  In a template, what it decodes is read as its input was
  (`Brando.Villain.TemplateView.decoded_as_read/3`): from rich text it is
  sanitized again, and from any other text escaped as a plain field is, so
  `%3Cb%3E` prints `<b>` as text.

  ## Examples

      iex> Brando.Villain.Filters.url_decode("%27Stop%21%27+said+Fred", %{})
      "'Stop!' said Fred"

      iex> Brando.Villain.Filters.url_decode("50%25 off 100%", %{})
      "50% off 100%"

      iex> Brando.Villain.Filters.url_decode("%E2%82%AC and 5%be", %{})
      "€ and 5%be"
  """
  def url_decode(value, _), do: value |> to_string() |> decode_www_form(<<>>)

  defguardp is_hex(char) when char in ?0..?9 or char in ?a..?f or char in ?A..?F

  defp decode_www_form(<<?+, rest::binary>>, acc), do: decode_www_form(rest, <<acc::binary, ?\s>>)

  defp decode_www_form(<<?%, hi, lo, rest::binary>>, acc) when is_hex(hi) and is_hex(lo) do
    lead = String.to_integer(<<hi, lo>>, 16)

    case decode_char(rest, <<lead>>, utf8_length(lead) - 1) do
      {:ok, char, rest} -> decode_www_form(rest, <<acc::binary, char::binary>>)
      :error -> decode_www_form(rest, <<acc::binary, ?%, hi, lo>>)
    end
  end

  defp decode_www_form(<<char, rest::binary>>, acc), do: decode_www_form(rest, <<acc::binary, char>>)
  defp decode_www_form(<<>>, acc), do: acc

  # The escapes of one character after its first byte: `{:ok, char, rest}`
  # when they make a valid UTF-8 character
  defp decode_char(rest, bytes, 0), do: if(String.valid?(bytes), do: {:ok, bytes, rest}, else: :error)

  defp decode_char(<<?%, hi, lo, rest::binary>>, bytes, more) when is_hex(hi) and is_hex(lo),
    do: decode_char(rest, <<bytes::binary, String.to_integer(<<hi, lo>>, 16)>>, more - 1)

  defp decode_char(_rest, _bytes, _more), do: :error

  # How many bytes a UTF-8 character with this first byte has; 1 for a byte
  # no character starts with, which `String.valid?/1` then refuses
  defp utf8_length(byte) when byte in 0xC2..0xDF, do: 2
  defp utf8_length(byte) when byte in 0xE0..0xEF, do: 3
  defp utf8_length(byte) when byte in 0xF0..0xF4, do: 4
  defp utf8_length(_byte), do: 1

  @doc """
  Encodes a string for a URL. Character references are encoded as the
  characters they stand for: a `string` or `text` var reaches Liquid escaped,
  and its query keeps the `&` the editor typed.

  ## Examples

      iex> Brando.Villain.Filters.url_encode("john@liquid.com", %{})
      "john%40liquid.com"

      iex> Brando.Villain.Filters.url_encode("Tetsuro Takara", %{})
      "Tetsuro+Takara"

      iex> Brando.Villain.Filters.url_encode("Tom &amp; Jerry", %{})
      "Tom+%26+Jerry"
  """
  def url_encode(value, _), do: value |> to_string() |> HtmlEntities.decode() |> URI.encode_www_form()

  @doc """
  Base encode 64 string without padding

  ## Examples

      iex> Brando.Villain.Filters.base_encode64(~s(<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 93 107"><path d='M74,74a42,42 0,1,0-57,0l28,29a42,41 0,0,0 0-57' fill='#00a3dc' fill-rule='evenodd'/></svg>), %{})
      "PHN2ZyB4bWxucz0iaHR0cDovL3d3dy53My5vcmcvMjAwMC9zdmciIHZpZXdCb3g9IjAgMCA5MyAxMDciPjxwYXRoIGQ9J003NCw3NGE0Miw0MiAwLDEsMC01NywwbDI4LDI5YTQyLDQxIDAsMCwwIDAtNTcnIGZpbGw9JyMwMGEzZGMnIGZpbGwtcnVsZT0nZXZlbm9kZCcvPjwvc3ZnPg"
  """
  def base_encode64(value, _), do: Base.encode64(value, padding: false)

  @doc """
  Creates an array including only the objects with a given property value, or
  any truthy value by default.

  ## Examples

      iex> Brando.Villain.Filters.where([%{"b" => 2}, %{"b" => 1}], "b", 1, %{})
      [%{"b" => 1}]

  A list that is nil gives an empty list, as in Liquid.

      iex> Brando.Villain.Filters.where(nil, "b", 1, %{})
      []

  An atom field matches its text, as a template reads it
  (`Brando.Villain.TemplateView.atom_text/1`).

      iex> Brando.Villain.Filters.where([%{status: :draft}, %{status: :published}], "status", "draft", %{})
      [%{status: :draft}]
  """
  def where(nil, _key, _value, _), do: []

  def where(list, key, value, _) when is_list(list) and is_binary(value),
    do: Enum.filter(list, &(&1 |> Liquex.Indifferent.get(key) |> TemplateView.atom_text() == value))

  def where(list, key, value, _), do: Liquex.Collection.where(list, key, value)

  @doc """
  Creates an array including only the objects with a given truthy property value

  ## Examples

      iex> Brando.Villain.Filters.where([%{"b" => true, "value" => 1}, %{"b" => 1, "value" => 2}, %{"b" => false, "value" => 3}], "b", %{})
      [%{"b" => true, "value" => 1}, %{"b" => 1, "value" => 2}]
  """
  def where(nil, _key, _), do: []
  def where(list, key, _), do: Liquex.Collection.where(list, key)

  def zero_pad(number, length \\ 3, _) do
    Brando.HTML.zero_pad(number, length)
  end

  def timezone(date, "default", _) do
    DateTime.shift_zone!(date, Brando.timezone())
  end

  def timezone(date, timezone, _) do
    DateTime.shift_zone!(date, timezone)
  end

  @doc """
  Converts `value` timestamp into another date `format`.
  The format for this syntax is the same as strftime. The input uses the same format as Ruby’s Time.parse.

  Month and weekday names follow the language given as a second argument:
  `%B` and `%A` in full (`desember`, `tirsdag`), `%b` and `%a` abbreviated
  (`Dec` and `Tue` in English, `des.` and `tir.` in Norwegian, a name of three
  letters or fewer written out: `mai`).
  ## Examples
      iex> Brando.Villain.Filters.date(~D[2000-01-01], "%m/%d/%Y", %{})
      "01/01/2000"
      iex> Brando.Villain.Filters.date(~N[2020-07-06 15:00:00.000000], "%m/%d/%Y", %{})
      "07/06/2020"
      iex> Brando.Villain.Filters.date(~U[2020-07-06 15:00:00.000000Z], "%m/%d/%Y", %{})
      "07/06/2020"
  """

  def date(%Date{} = value, format, _) do
    Utils.Datetime.format_datetime(value, format, nil)
  end

  def date(%DateTime{} = value, format, _) do
    value
    |> DateTime.shift_zone!(Brando.timezone())
    |> Utils.Datetime.format_datetime(format, nil)
  end

  def date(%NaiveDateTime{} = value, format, _), do: Utils.Datetime.format_datetime(value, format, nil)

  def date(nil, _format, _context), do: ""
  def date("now", format, context), do: date(DateTime.utc_now(), format, context)
  def date("today", format, context), do: date(Date.utc_today(), format, context)

  def date(value, format, context) when is_binary(value), do: format_string(value, &date(&1, format, context))

  # {{ entry.inserted_at | date:"%-d. %B %Y","no" }}
  # = 4. januar 2022
  def date(%DateTime{} = value, format, locale, _) do
    Utils.Datetime.format_datetime(value, format, locale)
  end

  def date("now", format, locale, context), do: date(DateTime.utc_now(), format, locale, context)
  def date("today", format, locale, context), do: date(Date.utc_today(), format, locale, context)

  def date(value, format, locale, context) when is_binary(value),
    do: format_string(value, &date(&1, format, locale, context))

  def date(value, format, locale, _) do
    Utils.Datetime.format_datetime(value, format, locale)
  end

  # A string that is no date renders as it is rather than taking down the whole
  # template, and so does a date alone under a format that asks for its time.
  defp format_string(value, format) do
    case parse_date(value) do
      {:ok, date} -> format.(date)
      :error -> value
    end
  rescue
    KeyError -> value
  end

  # An ISO 8601 date and time, with or without an offset, or a date alone:
  # what a `datetime` and a `date` variable hold
  defp parse_date(value) do
    with {:error, _} <- DateTime.from_iso8601(value),
         {:error, _} <- NaiveDateTime.from_iso8601(value),
         {:error, _} <- Date.from_iso8601(value) do
      :error
    else
      {:ok, datetime, _offset} -> {:ok, datetime}
      {:ok, date} -> {:ok, date}
    end
  end

  # Escaped, with credentials left out: it prints whole structs
  def inspect(value, _) do
    value
    |> TemplateView.printable()
    |> Kernel.inspect(pretty: true)
    |> Brando.Villain.Parser.escape_var_value()
  end

  @doc """
  Prints text read from entry data as what it stands for, its markup live, where
  `{{ entry.title }}` would print it as text. The template's opt-in: use it only
  for a field whose markup you trust. Liquid in the value stays text.

  Rich text needs no `raw`: it arrives sanitized, to print as it is, and `raw`
  leaves it so, also after a filter or through `assign`
  (`Brando.Villain.TemplateView.read_as_rich_text/1`). What an editor typed
  in it stays text. A field of rendered blocks (`rendered_blocks`) prints as
  it is stored (`Brando.Villain.TemplateView.read_as_rendered_blocks/2`).

  ## Examples

      iex> Brando.Villain.Filters.raw("&lt;em&gt;Hi&lt;/em&gt; &#123;&#123; x &#125;&#125;", %{})
      "<em>Hi</em> &#123;{ x }}"
  """
  def raw(value, context) when is_binary(value) do
    cond do
      Brando.Villain.Markdown.template_context?(context) -> value
      html = TemplateView.rendered_blocks_html(value) -> Brando.Villain.InertLiquid.encode_delimiters(html)
      TemplateView.read_as_rich_text?(value) -> value
      true -> value |> HtmlEntities.decode() |> Brando.Villain.InertLiquid.encode_delimiters()
    end
  end

  def raw(value, _), do: value

  def rows(%{data: %{data: %{rows: rows}}}, _) do
    rows
  end

  def rows(data, _) do
    IO.warn("""

    ERROR: The `rows` filter can only be used on a legacy table struct.

    Got:
    #{Kernel.inspect(data, pretty: true)}

    Try {{ block.table_rows }} instead.

    """)

    []
  end

  def humanize(value, _), do: Brando.Utils.humanize(value)

  @doc """
  Get key from image.

  It is prefered to use |size:"thumb" instead of this, but keeping these for backwards
  compatibility

  TODO: Remove before 1.0
  """
  @deprecated "Use `|size:\"large\"` instead"
  def large(%Brando.Images.Image{} = img, _) do
    assigns = %{
      src: img,
      opts: [
        key: :large,
        prefix: Brando.Utils.media_url()
      ]
    }

    ~H"""
    <Brando.HTML.picture src={@src} opts={@opts} />
    """
    |> Phoenix.LiveViewTest.rendered_to_string()
  end

  @deprecated "Use `|size:\"large\"` instead"
  def large(img, _) do
    assigns = %{
      src: img,
      opts: [
        key: :large
      ]
    }

    ~H"""
    <Brando.HTML.picture src={@src} opts={@opts} />
    """
    |> Phoenix.LiveViewTest.rendered_to_string()
  end

  @deprecated "Use `|size:\"xlarge\"` instead"
  def xlarge(%Brando.Images.Image{} = img, _) do
    assigns = %{
      src: img,
      opts: [
        key: :xlarge,
        prefix: Brando.Utils.media_url()
      ]
    }

    ~H"""
    <Brando.HTML.picture src={@src} opts={@opts} />
    """
    |> Phoenix.LiveViewTest.rendered_to_string()
  end

  @deprecated "Use `|size:\"xlarge\"` instead"
  def xlarge(img, _) do
    assigns = %{
      src: img,
      opts: [
        key: :xlarge
      ]
    }

    ~H"""
    <Brando.HTML.picture src={@src} opts={@opts} />
    """
    |> Phoenix.LiveViewTest.rendered_to_string()
  end

  @doc """
  Get sized version of image
  """
  def size(%Brando.Images.Image{} = img, size, _) do
    assigns = %{
      src: img,
      opts: [
        key: size,
        prefix: Brando.Utils.media_url()
      ]
    }

    ~H"""
    <Brando.HTML.picture src={@src} opts={@opts} />
    """
    |> Phoenix.LiveViewTest.rendered_to_string()
  end

  def size(img, size, _) do
    assigns = %{
      src: img,
      opts: [
        key: size
      ]
    }

    ~H"""
    <Brando.HTML.picture src={@src} opts={@opts} />
    """
    |> Phoenix.LiveViewTest.rendered_to_string()
  end

  @doc """
  Get srcset picture of image

      {{ entry.cover|srcset:"Attivo.Team.Employee:cover" }}
      {{ entry.cover|srcset:"Attivo.Team.Employee:cover.listing_crop" }}

  """
  def srcset(%struct_type{} = img, srcset, _)
      when struct_type in [Brando.Images.Image] do
    assigns = %{
      src: img,
      opts: [
        placeholder: :svg,
        lazyload: true,
        srcset: srcset,
        prefix: Brando.Utils.media_url(),
        cache: img.updated_at
      ]
    }

    ~H"""
    <Brando.HTML.picture src={@src} opts={@opts} />
    """
    |> Phoenix.LiveViewTest.rendered_to_string()
  end

  def srcset(img, srcset, _) do
    assigns = %{
      src: img,
      opts: [
        placeholder: :svg,
        lazyload: true,
        srcset: srcset
      ]
    }

    ~H"""
    <Brando.HTML.picture src={@src} opts={@opts} />
    """
    |> Phoenix.LiveViewTest.rendered_to_string()
  end

  def filesize(size, _) do
    Brando.Utils.human_size(size)
  end

  @doc """
  Get entry publication date by publish_at OR inserted_at
  """
  def publish_date(%{publish_at: publish_at}, format, locale, _)
      when not is_nil(publish_at) do
    Utils.Datetime.format_datetime(publish_at, format, locale)
  end

  def publish_date(%{inserted_at: inserted_at}, format, locale, _) do
    Utils.Datetime.format_datetime(inserted_at, format, locale)
  end

  @doc """
  Attempt to get `entry`'s absolute URL through blueprint
  """
  def absolute_url(%{__struct__: schema} = entry, _) do
    schema.__absolute_url__(entry)
  end

  @doc """
  Emit JSON-LD for the entries a datasource block rendered.

  Builds an `ItemList` — or a `CollectionPage` wrapping one when given the
  `"page"` flag — from the same list the template just iterated, so the markup
  can never disagree with the HTML. See `Brando.JSONLD.Collection`.

      {{ entries | json_ld }}
      {{ entries | json_ld: "CreativeWork" }}
      {{ entries | json_ld: "Article", "page" }}

  The page variant takes its URL and language from the render context.
  """
  def json_ld(entries, context), do: json_ld(entries, nil, context)

  def json_ld(entries, "page", context), do: json_ld(entries, nil, "page", context)

  def json_ld(entries, type, _context) do
    entries
    |> Brando.JSONLD.Collection.from_entries(type: type)
    |> json_ld_script()
  end

  def json_ld(entries, type, "page", context) do
    page = %{
      url: Brando.Villain.raw_context(context, "url"),
      language: Context.get(context, "language")
    }

    entries
    |> Brando.JSONLD.Collection.from_entries(type: type, page: page)
    |> json_ld_script()
  end

  def json_ld(entries, type, _flag, context), do: json_ld(entries, type, context)

  defp json_ld_script(node) do
    node
    |> Brando.JSONLD.Collection.script()
    |> Phoenix.HTML.safe_to_string()
  end

  @doc """
  Prefix media url to file/image
  """
  def media_url(%Brando.Files.File{} = file, _) do
    Utils.media_url(file)
  end

  def media_url(%Brando.Images.Image{} = img, _) do
    Brando.Utils.img_url(img, :original, prefix: Brando.Utils.media_url())
  end

  def media_url(%Ecto.Association.NotLoaded{}, _) do
    require Logger

    Logger.error("""

    Tried calling the `media_url` filter on a not loaded association.
    If you are using datasources, make sure you have preloaded the assoications you are trying to access in the template

    """)

    ""
  end

  def media_url(nil, _) do
    ""
  end

  def media_url(binary, _) do
    Brando.Utils.media_url(binary)
  end

  def schema(%{__struct__: schema}, _) do
    to_string(schema)
  end

  def schema(_, _) do
    nil
  end

  def renderless(_, _) do
    ""
  end

  @doc """
  Get src of image
  """
  def src(%Brando.Images.Image{} = img, size, _) do
    Brando.Utils.img_url(img, size, prefix: Brando.Utils.media_url())
  end

  def src(img, size, _) do
    Brando.Utils.img_url(img, size)
  end

  def orientation(value, _), do: Brando.Images.get_image_orientation(value)

  @doc """
  Converts from markdown
  ## Examples
      iex> Brando.Villain.Filters.markdown("this is a **string**", %{}) |> String.trim("\\n")
      "<p>this is a <strong>string</strong></p>"
  """
  def markdown(%{value: str}, opts), do: markdown(str, opts)

  # Rich text is markup already: it gives that, sanitized as when it was read.
  # A `string` or `text` var reaches Liquid escaped: its character references
  # are read back as the characters the editor typed, so its `>` quotes and
  # code spans stay Markdown. The HTML is safe (`Brando.Markdown`).
  def markdown(str, _) when is_binary(str) do
    if html = TemplateView.rich_text_markup(str) do
      html
    else
      str
      |> HtmlEntities.decode()
      |> Brando.HTML.render_markdown()
      |> Phoenix.HTML.safe_to_string()
      |> Brando.Villain.InertLiquid.encode()
    end
  end

  @doc """
  Checks if `url` matches the current entry's `url`
  """
  def active(url, ctx) do
    if absolute_url = Map.get(ctx.variables, "url") do
      url = (String.starts_with?(url, "/") && url) || "/#{url}"
      (url == absolute_url && "active") || ""
    else
      ""
    end
  end

  def singular(%{__struct__: module}, _) do
    module.__naming__().singular
  end

  def singular(_, _) do
    ""
  end

  def slugify(nil, _) do
    ""
  end

  # Of the text as typed: a `string` var reaches Liquid escaped
  def slugify(str, _) when is_binary(str) do
    str |> HtmlEntities.decode() |> Brando.Utils.slugify()
  end

  # An address with a script or unknown scheme is no link: `nil`. As filters
  # the address and the text are HTML-escaped, as a string var's value is;
  # `link_url/1` and `link_text/1` give them as they are, for markup that
  # escapes them itself (`{% link %}`, `entry_link/1`).
  def link_url(%Var{type: :link} = var, _ctx),
    do: var |> Brando.Villain.Parser.typed_link_var() |> link_url() |> Brando.Villain.Parser.escape_var_value()

  def link_url(nil, _ctx), do: nil

  def link_url(%Var{type: :link} = var), do: var |> get_link_url() |> Brando.Villain.Parser.safe_url()
  def link_url(nil), do: nil

  def link_text(%Var{type: :link} = var), do: get_link_text(var)
  def link_text(nil), do: nil

  def link_text(%Var{type: :link} = var, _ctx) do
    var |> Brando.Villain.Parser.typed_link_var() |> link_text() |> Brando.Villain.Parser.escape_var_value()
  end

  def link_text(nil, _ctx) do
    nil
  end

  def link_target_blank(%Var{type: :link} = var, _ctx) do
    var.link_target_blank
  end

  def link_target_blank(nil, _ctx) do
    false
  end

  def i18n(value, _) when is_binary(value), do: value

  def i18n(string_map, ctx) when is_map(string_map) do
    current_locale = Access.get(ctx, "language")
    fallback_locale = Brando.Languages.default_language()

    translated_string = string_map[current_locale] || string_map[fallback_locale] || ""

    if translated_string == "" do
      string_map["en"] || ""
    else
      translated_string
    end
  end

  def i18n(_, _), do: ""

  @doc """
  The entry behind an identifier, such as a link var's (`card.identifier |
  get_entry`), or `nil`.

  An editor may link to an entry of any status, but the site shows only a
  published one: in the stored render an entry that is not published, or is
  in the trash, gives `nil`, so `{% if e %}` leaves it out. Publishing,
  unpublishing or deleting the entry renders the pages that link to it again.
  An editor's render (live preview, frontend edit mode) gives the entry
  whatever its status; the template can read `e.status` and compare it with
  text (`{% if e.status == "draft" %}`).

  An entry whose own blocks link to it is the entry being rendered: the form
  renders the blocks before it saves, so the stored row still has the values
  the save replaces. Its fields, status included, come from the render, and
  its associations are loaded from the database as for any other entry.
  """
  def get_entry(%Brando.Content.Identifier{} = identifier, ctx) do
    schema = identifier.schema

    case rendered_entry(identifier, ctx) do
      nil -> load_entry(identifier, preloads(schema), status_filter(schema))
      own -> if shown?(schema, Map.get(own, :status)), do: own_entry(identifier, own), else: nil
    end
  rescue
    _ -> nil
  end

  def get_entry(_, _) do
    nil
  end

  defp preloads(schema), do: Brando.Blueprint.preloads_for(schema, skip_blocks: true)

  defp load_entry(identifier, preloads, filter) do
    {:ok, [entry]} =
      Brando.Content.get_entries_from_identifiers(
        [identifier],
        Map.merge(%{preload: preloads}, filter)
      )

    entry
  end

  # The row with the fields the render has, which a form's render takes from
  # the save to come. Its associations are the row's, loaded as for any other
  # entry (the render's may be missing or hold unsaved changes); one whose key
  # the render changes (a new `parent_id`) is loaded again for that key.
  defp own_entry(%{schema: schema} = identifier, own) do
    preloads = preloads(schema)
    stored = load_entry(identifier, preloads, %{})
    entry = Map.merge(stored, Map.take(own, schema.__schema__(:fields)))

    case Enum.filter(preloads, &key_changed?(schema, &1, stored, entry)) do
      [] -> entry
      changed -> Brando.Repo.preload(entry, changed, force: true)
    end
  end

  defp key_changed?(schema, {name, _nested}, stored, entry), do: key_changed?(schema, name, stored, entry)

  defp key_changed?(schema, name, stored, entry) when is_atom(name) do
    case schema.__schema__(:association, name) do
      %Ecto.Association.BelongsTo{owner_key: key} -> Map.get(stored, key) != Map.get(entry, key)
      _ -> false
    end
  end

  defp key_changed?(_schema, _preload, _stored, _entry), do: false

  # The entry the render is for, when the identifier is its own
  defp rendered_entry(%{schema: schema, entry_id: id}, %Liquex.Context{} = ctx) when not is_nil(id) do
    case Brando.Villain.raw_context(ctx, "entry") do
      %{__struct__: ^schema, id: ^id} = entry -> entry
      _ -> nil
    end
  end

  defp rendered_entry(_identifier, _ctx), do: nil

  # The list query leaves out an entry in the trash. Brando keeps `status`
  # matching `publish_at` (a future one makes the entry pending, and
  # `Brando.Worker.EntryPublisher` publishes it when it comes), so a published
  # entry is one whose status says so.
  defp status_filter(schema) do
    if filter_status?(schema), do: %{status: :published}, else: %{}
  end

  defp shown?(schema, status), do: status == :published or not filter_status?(schema)

  defp filter_status?(schema),
    do: not Brando.FrontendEdit.annotating?() and Brando.Blueprint.publication_status?(schema)

  defp get_link_url(%{link_type: :url, value: url}), do: url
  defp get_link_url(%{link_type: :identifier, identifier: %{} = identifier}), do: Identifier.link_url(identifier)
  defp get_link_url(_), do: nil

  defp get_link_text(%{link_type: :url, link_text: text}), do: text

  defp get_link_text(%{link_type: :identifier, link_text: text})
       when not is_nil(text),
       do: text

  # The entry's title as text: a HEEx identifier stores it escaped
  defp get_link_text(%{link_type: :identifier, link_text: nil, identifier: %{title: _} = identifier}),
    do: Identifier.title_text(identifier)

  defp get_link_text(_), do: nil
end
