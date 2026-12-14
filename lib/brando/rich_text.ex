defmodule Brando.RichText do
  @moduledoc """
  Sanitizing, safety checks and identifier-link transformations for rich text.

  Rich text is parsed as browsers parse it and stored as that parse
  serializes, so what was checked is what browsers build. Comments and the
  elements whose content browsers read differently from other parsers are
  left out; everything else is kept, and markup that is not safe (scripts,
  event handlers, LiveView bindings, embedded documents, script addresses) is
  refused on save rather than stripped. Stored text that holds such markup
  renders without it (`render_html/1`). Unrelated raw HTML fields are not
  rewritten.
  """
  alias Brando.HTML.Tree
  alias Ecto.Changeset

  @protocols ~w(http https ftp ftps mailto tel callto sms cid xmpp)
  @unsafe_whitespace ~r/[\x{0000}-\x{0020}\x{007f}-\x{009f}\x{00a0}\x{1680}\x{180e}\x{2000}-\x{202f}\x{205f}\x{3000}\\]/u
  @unsafe_tags ~w(script style iframe object embed form input button textarea select svg math link meta base)

  def allowed_uri?(value) when is_binary(value) and value != "" do
    !Regex.match?(@unsafe_whitespace, value) &&
      case Regex.run(~r/^([a-z][a-z0-9+.-]*):/i, value, capture: :all_but_first) do
        [scheme] -> String.downcase(scheme) in @protocols
        nil -> true
      end
  end

  def allowed_uri?(_), do: false

  def normalize_url(value) when is_binary(value) do
    value = String.trim(value)

    value =
      if Regex.match?(~r/^(?:[a-z0-9-]+\.)+[a-z]{2,}(?::\d+)?(?:[\/?#]|$)/i, value), do: "https://" <> value, else: value

    if allowed_uri?(value), do: {:ok, value}, else: {:error, :invalid_url}
  end

  def normalize_url(_), do: {:error, :invalid_url}

  @unsafe_message "contains unsafe rich text or a link with an unsupported address"

  def validate_fields(changeset, fields) do
    Enum.reduce(fields, changeset, &sanitize_change(&2, &1))
  end

  # The field stores the sanitized text: what was checked is what browsers
  # parse. A field already refused (a row its own changeset checked too)
  # keeps its one error.
  defp sanitize_change(changeset, field) do
    refused? = Enum.any?(changeset.errors, &match?({^field, {@unsafe_message, _}}, &1))

    case !refused? && Changeset.fetch_change(changeset, field) do
      {:ok, nil} ->
        changeset

      {:ok, html} ->
        case sanitize_html(html) do
          {:ok, ^html} ->
            changeset

          {:ok, clean} ->
            Changeset.put_change(changeset, field, clean)

          :error ->
            Changeset.add_error(changeset, field, @unsafe_message)
        end

      _ ->
        changeset
    end
  end

  @doc """
  Validates the rich-text inputs of `module`'s default form
  (`validate_fields/2`), those in its subforms' rows included: a row is
  cast by its own module's changeset, and an embedded module has no form.
  """
  def validate_blueprint(changeset, module) do
    fields = if function_exported?(module, :__rich_text_fields__, 0), do: module.__rich_text_fields__(), else: []

    changeset
    |> validate_fields(fields)
    |> validate_rows(subform_fields(module))
  end

  @doc """
  Validates the rich-text inputs of `form`, the form an editor saves from
  (`validate_fields/2`): its top-level `:rich_text` inputs and those in its
  subforms' rows. A field `form` draws as plain text is left as it is.

  The admin form runs it after the schema's changeset, which checks by the
  default form (`validate_blueprint/2`), so a rich-text input only a named
  form declares is checked when that form saves. A save that comes from no
  form is checked by the default form only. `nil` checks nothing.
  """
  def validate_form(changeset, %{tabs: _} = form) do
    changeset
    |> validate_fields(top_level_fields(form))
    |> validate_rows(subform_fields(form))
  end

  def validate_form(changeset, _form), do: changeset

  @doc """
  Checks `form`'s rich text again (`validate_form/2`) in a changeset an
  earlier check refused and whose values may have changed since with no
  cast, like the admin form's when another editor corrects a value: the
  unsafe-rich-text errors that check left on `form`'s fields and rows are
  dropped first. Any other error keeps the changeset invalid.
  """
  def recheck_form(changeset, %{tabs: _} = form) do
    changeset
    |> drop_unsafe_errors(top_level_fields(form))
    |> drop_row_errors(subform_fields(form))
    |> validate_form(form)
  end

  def recheck_form(changeset, _form), do: changeset

  @doc """
  Whether the rich-text check refused `field`'s value in `changeset`: the
  field, or a field of one of its rows, has the check's unsafe-rich-text
  error. A value the check rewrote and accepted is not refused.
  """
  def refused?(%Changeset{} = changeset, field) do
    Enum.any?(changeset.errors, &match?({^field, {@unsafe_message, _}}, &1)) or
      case Map.fetch(changeset.changes, field) do
        {:ok, rows} when is_list(rows) -> Enum.any?(rows, &refused_row?/1)
        {:ok, %Changeset{} = row} -> refused_row?(row)
        _ -> false
      end
  end

  defp refused_row?(%Changeset{errors: errors}), do: Enum.any?(errors, &match?({_, {@unsafe_message, _}}, &1))
  defp refused_row?(_row), do: false

  defp drop_unsafe_errors(%Changeset{} = changeset, fields) do
    errors = Enum.reject(changeset.errors, fn {field, {message, _}} -> field in fields and message == @unsafe_message end)

    if errors == changeset.errors,
      do: changeset,
      else: %{changeset | errors: errors, valid?: errors == [] and nested_valid?(changeset.changes)}
  end

  defp drop_unsafe_errors(row, _fields), do: row

  defp drop_row_errors(changeset, specs) do
    changeset =
      Enum.reduce(specs, changeset, fn {relation, fields}, changeset ->
        case Map.fetch(changeset.changes, relation) do
          {:ok, rows} when is_list(rows) ->
            put_in(changeset.changes[relation], Enum.map(rows, &drop_unsafe_errors(&1, fields)))

          {:ok, %Changeset{} = row} ->
            put_in(changeset.changes[relation], drop_unsafe_errors(row, fields))

          _ ->
            changeset
        end
      end)

    %{changeset | valid?: changeset.errors == [] and nested_valid?(changeset.changes)}
  end

  # Whether the rows among `changes` are valid
  defp nested_valid?(changes) do
    Enum.all?(Map.values(changes), fn
      %Changeset{valid?: valid?} -> valid?
      [%Changeset{} | _] = rows -> Enum.all?(rows, &row_valid?/1)
      _ -> true
    end)
  end

  # The `:rich_text` inputs at the top of a form, not in its subforms
  defp top_level_fields(form), do: for({name, :rich_text} <- top_level_inputs(form), do: name)

  # `{name, type}` for each input at the top of a form
  defp top_level_inputs(%{tabs: tabs}) do
    for tab <- tabs,
        fieldset <- tab.fields,
        %Brando.Blueprint.Forms.Input{type: type, name: name} <- Map.get(fieldset, :fields, []),
        do: {name, type}
  end

  defp top_level_inputs(_form), do: []

  @doc """
  Validates the rich-text inputs in the rows of the subforms `relations` in
  `changeset`, as `validate_blueprint/2` does for the rows a cast puts
  there. For rows put on the changeset after the module's changeset ran,
  like the admin form's transformer subforms. `form` is the form that
  draws the rows, or a blueprint module for its default form.
  """
  def validate_subform_rows(changeset, form, relations) do
    specs = for {relation, _} = spec <- subform_fields(form), relation in relations, do: spec
    validate_rows(changeset, specs)
  end

  @doc """
  The fields of `module` that are printed as rich text: those its default
  form draws as a `:rich_text` input at its top level
  (`__rich_text_fields__/0`), and those only named forms draw, each as a
  `:rich_text` input. A field the default form draws as any other input
  is not, nor is one a named form draws as rich text and another as any
  other input: when forms disagree, the default form decides.

  A save checks by other rules: the default form
  (`__rich_text_fields__/0`, `validate_blueprint/2`), and the form it comes
  from (`validate_form/2`).
  """
  @spec fields_for_printing(module()) :: [atom()]
  def fields_for_printing(module) when is_atom(module) do
    if function_exported?(module, :__forms__, 0) do
      inputs = for form <- module.__forms__(), input <- top_level_inputs(form), do: input

      default = if function_exported?(module, :__rich_text_fields__, 0), do: module.__rich_text_fields__(), else: []
      printable_fields(default, inputs)
    else
      []
    end
  end

  @doc """
  The fields of `module`'s `relation` rows that are printed as rich text,
  by the rule `fields_for_printing/1` has for top-level fields, read from
  the inputs of the subforms on `relation`: those the default form draws
  as a `:rich_text` input, and those only named forms draw, each as a
  `:rich_text` input. When forms disagree on a field, the default form
  decides, and a field it does not draw is not rich text.

  Nil when no form of `module` has a subform on `relation` that draws the
  rows' fields (one a component draws, with no fields of its own, does
  not): its rows print by their own schema's forms.

  A save checks rows by other rules: the default form
  (`validate_blueprint/2`), and the form it comes from (`validate_form/2`).
  """
  @spec row_fields_for_printing(module(), atom() | String.t()) :: [atom()] | nil
  def row_fields_for_printing(module, relation) when is_atom(module) do
    relation = to_string(relation)
    forms = if function_exported?(module, :__forms__, 0), do: module.__forms__(), else: []

    if Enum.any?(forms, &(subforms(&1, relation) != [])) do
      inputs = for form <- forms, input <- subform_inputs(form, relation), do: input

      default = if function_exported?(module, :__form__, 0), do: module.__form__(), else: nil
      default_rich = for {name, :rich_text} <- subform_inputs(default, relation), do: name
      printable_fields(default_rich, inputs)
    end
  end

  # A form's subforms on `relation` that draw their rows' fields: one a
  # component draws, with no fields of its own, gives no rule
  defp subforms(%{tabs: tabs}, relation) do
    for tab <- tabs,
        fieldset <- tab.fields,
        %Brando.Blueprint.Forms.Subform{name: name} = subform <- Map.get(fieldset, :fields, []),
        Atom.to_string(name) == relation,
        not match?(%{component: component, sub_fields: []} when not is_nil(component), subform),
        do: subform
  end

  defp subforms(_form, _relation), do: []

  # `{name, type}` for each input in a form's subforms on `relation`
  defp subform_inputs(form, relation) do
    for %Brando.Blueprint.Forms.Subform{sub_fields: sub_fields} <- subforms(form, relation),
        %Brando.Blueprint.Forms.Input{type: type, name: field} <- sub_fields,
        do: {field, type}
  end

  @doc false
  # Also used by migrate55 with the literal inputs it can read before compilation.
  def printable_fields(default_rich, inputs), do: Enum.uniq(default_rich ++ rich_everywhere(inputs))

  # The names among `{name, type}` inputs drawn only as `:rich_text`, sorted
  defp rich_everywhere(inputs) do
    Enum.sort(
      for {name, types} <- Enum.group_by(inputs, &elem(&1, 0), &elem(&1, 1)),
          Enum.all?(types, &(&1 == :rich_text)),
          do: name
    )
  end

  # `{relation, fields}` for each subform with rich text of a form, or of a
  # module's default form
  defp subform_fields(%{tabs: tabs}) do
    for tab <- tabs,
        fieldset <- tab.fields,
        %Brando.Blueprint.Forms.Subform{name: name, sub_fields: sub_fields} <- Map.get(fieldset, :fields, []),
        fields = row_fields(sub_fields),
        fields != [],
        do: {name, fields}
  end

  defp subform_fields(module) when is_atom(module) and not is_nil(module) do
    if function_exported?(module, :__form__, 0), do: subform_fields(module.__form__()), else: []
  end

  defp subform_fields(_), do: []

  defp row_fields(sub_fields),
    do: for(%Brando.Blueprint.Forms.Input{type: :rich_text, name: field} <- sub_fields, do: field)

  # The rows cast into `changeset`, checked as top-level rich text is: only
  # changed values. A row without a primary key (an embed sent without its
  # id) is cast as new on every save, so one kept exactly as stored keeps
  # its text unchecked; each stored row excuses one such row.
  defp validate_rows(changeset, specs) do
    Enum.reduce(specs, changeset, fn {relation, fields}, changeset ->
      stored = stored_rows(Map.get(changeset.data, relation))

      case Map.fetch(changeset.changes, relation) do
        {:ok, rows} when is_list(rows) ->
          {rows, _stored} = Enum.map_reduce(rows, stored, &validate_row(&1, fields, &2))
          put_rows(changeset, relation, rows, Enum.all?(rows, &row_valid?/1))

        {:ok, %Changeset{} = row} ->
          {row, _stored} = validate_row(row, fields, stored)
          put_rows(changeset, relation, row, row.valid?)

        _ ->
          changeset
      end
    end)
  end

  # The row, checked unless a stored row keeps it, and the stored rows left
  defp validate_row(%Changeset{action: action} = row, fields, stored) when action not in [:replace, :delete] do
    case Enum.split_while(stored, &(not kept?(row, &1))) do
      {_, []} -> {validate_fields(row, fields), stored}
      {before, [_kept | rest]} -> {row, before ++ rest}
    end
  end

  defp validate_row(row, _fields, stored), do: {row, stored}

  # The row's own columns (embeds included) as stored; a row sent without
  # its primary key is compared without it.
  defp kept?(%Changeset{data: %module{}} = row, stored) do
    applied = Changeset.apply_changes(row)
    new? = applied |> Ecto.primary_key() |> Keyword.values() |> Enum.all?(&is_nil/1)
    keys = if new?, do: module.__schema__(:fields) -- module.__schema__(:primary_key), else: module.__schema__(:fields)
    Map.take(applied, keys) == Map.take(stored, keys)
  end

  defp kept?(_row, _stored), do: false

  defp stored_rows(rows) when is_list(rows), do: rows
  defp stored_rows(%Ecto.Association.NotLoaded{}), do: []
  defp stored_rows(%{} = row), do: [row]
  defp stored_rows(_), do: []

  defp row_valid?(%Changeset{valid?: valid?}), do: valid?
  defp row_valid?(_), do: true

  defp put_rows(changeset, relation, rows, rows_valid?) do
    %{changeset | changes: Map.put(changeset.changes, relation, rows), valid?: changeset.valid? and rows_valid?}
  end

  # Rich text is parsed as browsers parse it, by html5ever (through ammonia,
  # which `MDEx` bundles), and serialized again. The checks below read that
  # serialization, in which every tag, attribute and text is unambiguous, so
  # they see the elements a browser builds, not those another parser builds
  # from the same string.
  #
  # The tags kept for the checks to see: HTML's own (also those refused
  # below), and SVG's. Other tags are left out and their content kept.
  @html_tags ~w(a abbr acronym address area article aside audio b bdi bdo big blockquote br button canvas
                caption center cite code col colgroup data datalist dd del details dfn dialog div dl dt em
                embed fieldset figcaption figure font footer form h1 h2 h3 h4 h5 h6 header hgroup hr i
                iframe img input ins kbd label legend li link main map mark marquee menu meta meter nav
                nobr object ol optgroup option output p picture pre progress q rp rt ruby s samp script
                search section select slot small source span strike strong style sub summary sup table
                tbody td textarea tfoot th thead time tr track tt u ul var video wbr math svg base)
  @svg_tags ~w(svg g path circle ellipse line polyline polygon rect text tspan textPath defs use symbol desc
               metadata linearGradient radialGradient stop clipPath mask pattern image marker filter switch
               view feBlend feColorMatrix feComponentTransfer feComposite feConvolveMatrix
               feDiffuseLighting feDisplacementMap feDistantLight feDropShadow feFlood feFuncA feFuncB
               feFuncG feFuncR feGaussianBlur feImage feMerge feMergeNode feMorphology feOffset
               fePointLight feSpecularLighting feSpotLight feTile feTurbulence foreignObject animate set
               animateMotion animateTransform mpath)
  # Comments, CDATA and the elements whose content browsers read differently
  # from other parsers, or not at all: removed with their content when rich
  # text is sanitized, refused when it is checked.
  @hidden_tags ~w(xmp noembed noframes noscript plaintext template title)
  # Schemes kept for the checks to see, which refuse those not in
  # `@protocols` as before. Ammonia drops an address with any other scheme.
  @schemes @protocols ++
             ~w(javascript vbscript livescript mocha data file blob filesystem about entry ws wss irc ircs
                git ssh sftp news nntp ldap urn geo maps webcal skype viber whatsapp tg signal slack
                msteams zoommtg facetime facetime-audio spotify market intent itms-apps magnet bitcoin
                chrome chrome-extension ms-settings)

  @doc """
  Sanitize rich text: `{:ok, html}` with comments, CDATA and the elements
  in which browsers and other parsers read content differently (`xmp`,
  `noembed`, `noframes`, `noscript`, `plaintext`, `template`, `title`) left
  out, everything else serialized as browsers parse it; or `:error` when it
  holds an unsafe element, attribute or address.
  """
  @spec sanitize_html(term()) :: {:ok, String.t()} | :error
  def sanitize_html(html) when is_binary(html) do
    clean = canonical(html, @html_tags, @hidden_tags)
    if safe_tokens?(clean, @unsafe_tags), do: {:ok, clean}, else: :error
  end

  def sanitize_html(_), do: :error

  @doc """
  Rich text as it may be rendered: sanitized (`sanitize_html/1`), with the
  unsafe markup that saving it now would refuse removed, an element with
  what it holds, and the rest of its markup kept. `nil` stays `nil`, so an
  empty value is still falsy in a template (`{% if intro %}`).

  For rich text stored before it was sanitized on save, such as `rich_text`
  vars saved when they were called `html`.
  """
  @spec render_html(term()) :: String.t() | nil
  def render_html(html) when is_binary(html) do
    safe =
      html
      |> canonical(@html_tags -- @unsafe_tags, @unsafe_tags ++ @hidden_tags)
      |> without_refused_attributes()

    # Some markup reads differently when parsed again (a heading inside a
    # heading): its sanitized form, once that is stable, is rendered instead.
    case sanitize_html(safe) do
      {:ok, ^safe} -> safe
      {:ok, clean} -> if sanitize_html(clean) == {:ok, clean}, do: clean, else: text_only(html)
      :error -> text_only(html)
    end
  end

  def render_html(nil), do: nil
  def render_html(other), do: other |> to_string() |> render_html()

  # The text, as browsers parse it, without any element or what the hidden,
  # script and style elements hold.
  defp text_only(html) do
    MDEx.safe_html(html,
      sanitize: [
        tags: [],
        clean_content_tags: @hidden_tags ++ ~w(script style),
        generic_attribute_prefixes: [],
        generic_attributes: [],
        tag_attributes: %{},
        tag_attribute_values: %{},
        url_schemes: [],
        link_rel: nil,
        allowed_classes: %{},
        strip_comments: true,
        id_prefix: nil
      ],
      escape: [content: false, curly_braces_in_code: false]
    )
  end

  @doc """
  Whether `html`, as it is, is safe rich text: no unsafe element,
  attribute or address, and no comment, CDATA or element that
  `sanitize_html/1` would leave out.
  """
  def safe_html?(html) when is_binary(html) do
    case checked_tokens(html, @html_tags ++ @hidden_tags) do
      {:ok, tokens} -> Enum.all?(tokens, &safe_token?(&1, @unsafe_tags ++ @hidden_tags))
      :error -> false
    end
  end

  def safe_html?(nil), do: true
  def safe_html?(_), do: false

  @unsafe_svg_tags ~w(script foreignobject iframe object embed style link meta base animate set handler
                      animatemotion animatetransform)

  @doc """
  Whether `code` is one inline `<svg>` without scripts, event handlers,
  embedded documents or script URLs. Animation elements are refused too:
  they can rewrite an attribute such as `href` after the check.
  """
  def safe_svg?(code) when is_binary(code) do
    # Comments and blank text around the root are allowed, as in an
    # exported icon; inside it, a comment is refused.
    around? = &(match?({:comment, _}, &1) or match?({:text, ""}, trim(&1)))

    with {:ok, tokens} <- checked_tokens(code, @html_tags ++ @svg_tags ++ @hidden_tags),
         [{:start, "svg", _} | _] = tokens <- Enum.drop_while(tokens, around?),
         {:ok, rest} <- close(tokens, 0),
         true <- Enum.all?(rest, around?) do
      tokens
      |> Enum.take(length(tokens) - length(rest))
      |> Enum.all?(&safe_token?(&1, @unsafe_svg_tags ++ (@hidden_tags -- ["title"])))
    else
      _ -> false
    end
  end

  def safe_svg?(_), do: false

  defp trim({:text, text}), do: {:text, String.trim(text)}
  defp trim(token), do: token

  # The tokens after the element the first token opens.
  @void ~w(area base br col embed hr img input link meta param source track wbr keygen)
  defp close([{:start, name, _} | rest], depth) when name in @void, do: close(rest, depth)
  defp close([{:start, _, _} | rest], depth), do: close(rest, depth + 1)
  defp close([{:end, _} | rest], 1), do: {:ok, rest}
  defp close([{:end, _} | rest], depth), do: close(rest, depth - 1)
  defp close([_ | rest], depth), do: close(rest, depth)
  defp close([], _depth), do: :error

  # The checks above see the text as it is stored only after `sanitize_html/1`.
  # Text checked and kept as it is must lose no tag in the canonical form:
  # the attributes of one left out would go unseen (a custom element; `body`,
  # whose attributes a page merges into its own body; table rows outside a
  # table; HTML inside an svg's `desc`). So it may hold no tag name the list
  # lacks, and the names a browser could read as tags in it (in text and
  # attributes too) must appear, in order, among the canonical start tags.
  # In order, so an element a parser adds (a `tbody`, the `br` of `</br>`)
  # does not stand in for one it dropped, even of the same name. Tag names
  # are lowercased in ASCII only, as browsers do.
  @tag_name ~r{<([a-zA-Z][^\t\n\f\r />]*)}
  defp checked_tokens(html, tags) do
    known = MapSet.new(tags, &String.downcase(&1, :ascii))
    names = for [name] <- Regex.scan(@tag_name, html, capture: :all_but_first), do: tag_key(name)

    with true <- Enum.all?(names, &(&1 in known or &1 == "img")),
         {:ok, tokens} <- html |> canonical(tags, nil) |> String.trim() |> tokens(),
         true <- kept_all?(names, tokens) do
      {:ok, tokens}
    else
      _ -> :error
    end
  end

  # Parsers read `<image>` as `<img>`.
  defp tag_key(name) do
    case String.downcase(name, :ascii) do
      "image" -> "img"
      name -> name
    end
  end

  # The text's tag names, in order, among the canonical start tags.
  defp kept_all?(wanted, tokens) do
    kept = for {:start, tag, _} <- tokens, do: tag_key(tag)
    subsequence?(wanted, kept)
  end

  defp subsequence?([], _kept), do: true
  defp subsequence?(_wanted, []), do: false
  defp subsequence?([name | wanted], [name | kept]), do: subsequence?(wanted, kept)
  defp subsequence?(wanted, [_ | kept]), do: subsequence?(wanted, kept)

  # `tags` kept, `removed` left out with what they hold, and comments with
  # them; `nil` removes neither.
  defp canonical(html, tags, removed) do
    MDEx.safe_html(html,
      sanitize: [
        tags: tags,
        clean_content_tags: removed || [],
        # Keep the full style for safe_attribute?/1. MDEx would otherwise
        # strip individual properties before we can reject the whole attribute.
        filter_style_properties: nil,
        generic_attribute_prefixes: [""],
        generic_attributes: [],
        tag_attributes: %{},
        tag_attribute_values: %{},
        url_schemes: @schemes,
        url_relative: :passthrough,
        link_rel: nil,
        allowed_classes: %{},
        strip_comments: removed != nil,
        id_prefix: nil
      ],
      escape: [content: false, curly_braces_in_code: false]
    )
    |> keep_pre_line_break()
  end

  # A parser drops the line break right after `<pre>`, so a `pre` whose text
  # starts with one is written with another, as browsers serialize it;
  # ammonia leaves it out, and each save lost a blank line.
  defp keep_pre_line_break(html) do
    with true <- String.contains?(html, "<pre"),
         {:ok, pieces} <- pieces(html) do
      pieces
      |> Enum.chunk_every(2, 1)
      |> Enum.map_join(fn
        [{{:start, "pre", _}, tag}, {{:text, "\n" <> _}, _}] -> tag <> "\n"
        [{_token, whole} | _] -> whole
      end)
    else
      _ -> html
    end
  end

  defp safe_tokens?(html, refused) do
    case tokens(html) do
      {:ok, tokens} -> Enum.all?(tokens, &safe_token?(&1, refused))
      :error -> false
    end
  end

  defp safe_token?({:start, tag, attrs}, refused),
    do: String.downcase(tag, :ascii) not in refused and Enum.all?(attrs, &safe_attribute?/1)

  defp safe_token?({:comment, _}, _refused), do: false
  defp safe_token?(_token, _refused), do: true

  # The serialization ammonia writes: text without `<`, comments, end tags,
  # and start tags whose attribute values are double-quoted with `&`, `"` and
  # non-breaking spaces escaped. Anything else, such as an attribute name a
  # browser would read differently, fails the check.
  @token ~r{\G(?:([^<]+)|<!--(.*?)-->|</([a-zA-Z][a-zA-Z0-9-]*)>|<([a-zA-Z][a-zA-Z0-9-]*)((?: [a-zA-Z_:][-a-zA-Z0-9_:.]*="[^"]*")*)>)}s
  @attribute ~r{ ([a-zA-Z_:][-a-zA-Z0-9_:.]*)="([^"]*)"}

  defp tokens(html) do
    with {:ok, pieces} <- pieces(html), do: {:ok, Enum.map(pieces, &elem(&1, 0))}
  end

  # Each token with the text it was read from
  defp pieces(html), do: pieces(html, 0, [])

  defp pieces(html, offset, acc) when offset >= byte_size(html), do: {:ok, Enum.reverse(acc)}

  defp pieces(html, offset, acc) do
    case Regex.run(@token, html, offset: offset, capture: :all) do
      [whole | _] = match -> pieces(html, offset + byte_size(whole), [{token(match), whole} | acc])
      nil -> :error
    end
  end

  defp token([_whole, text]), do: {:text, text}
  defp token([_whole, "", comment]), do: {:comment, comment}
  defp token([_whole, "", _, tag]), do: {:end, tag}
  defp token([_whole, "", _, "", tag, attrs]), do: {:start, tag, attributes(attrs)}
  defp token([_whole, "", _, "", tag]), do: {:start, tag, []}

  defp attributes(attrs) do
    for [_, name, value] <- Regex.scan(@attribute, attrs), do: {String.downcase(name, :ascii), unescape(value)}
  end

  defp unescape(value),
    do: value |> String.replace("&quot;", "\"") |> String.replace("&nbsp;", "\u00a0") |> String.replace("&amp;", "&")

  defp safe_attribute?({name, value}) do
    cond do
      String.starts_with?(name, ["on", "phx-", "data-phx-"]) -> false
      name in ["href", "src", "xlink:href", "action", "formaction"] -> allowed_uri?(value)
      name == "srcdoc" -> false
      name == "style" -> !Regex.match?(~r/(?:url\s*\(|expression\s*\(|@import|\\)/i, value)
      true -> true
    end
  end

  # Sanitized text without the attributes `safe_attribute?/1` refuses. The
  # text holds no element whose content is raw text (they are removed with
  # it), so each start tag is one token. `nil` when it cannot be tokenized.
  defp without_refused_attributes(html) do
    case pieces(html) do
      {:ok, pieces} -> pieces |> Enum.map(&safe_piece/1) |> IO.iodata_to_binary()
      :error -> nil
    end
  end

  defp safe_piece({{:start, tag, attrs}, whole}), do: start_tag(tag, whole, attrs)

  defp safe_piece({_token, whole}), do: whole

  # The start tag with its safe attributes, each as it was written
  defp start_tag(tag, whole, attrs) do
    written = for [attribute | _] <- Regex.scan(@attribute, whole), do: attribute
    ["<", tag, for({attribute, written} <- Enum.zip(attrs, written), safe_attribute?(attribute), do: written), ">"]
  end

  def update_identifier_url(html, identifier_id, url) when is_binary(html) and is_integer(identifier_id) do
    if allowed_uri?(url),
      do: html |> Tree.parse_fragment() |> relink_identifier(to_string(identifier_id), url),
      else: :unchanged
  end

  def update_identifier_url(_, _, _), do: :unchanged

  defp relink_identifier(nodes, id, url) do
    matching = identifier_anchors(nodes, id)

    if Enum.any?(matching, fn {_, attrs, _} -> List.keyfind(attrs, "href", 0) != {"href", url} end) do
      updated = Tree.map(nodes, &relink_anchor(&1, id, url))
      {:updated, Tree.to_html(updated)}
    else
      :unchanged
    end
  end

  defp relink_anchor({"a", attrs, children}, id, url) do
    if List.keyfind(attrs, "data-identifier-id", 0) == {"data-identifier-id", id} do
      {"a", List.keystore(attrs, "href", 0, {"href", url}), children}
    else
      {"a", attrs, children}
    end
  end

  defp relink_anchor(node, _id, _url), do: node

  def contains_identifier?(html, identifier_id) when is_binary(html) and is_integer(identifier_id),
    do: html |> Tree.parse_fragment() |> identifier_anchors(to_string(identifier_id)) != []

  def contains_identifier?(_, _), do: false

  defp identifier_anchors(nodes, id),
    do: Tree.find(nodes, &(match?({"a", _, _}, &1) and Tree.attr(&1, "data-identifier-id") == id))
end
