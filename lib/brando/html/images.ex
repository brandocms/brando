defmodule Brando.HTML.Images do
  @moduledoc """
  HTML functions for rendering image/picture tags
  """

  use Phoenix.Component

  alias Brando.Blueprint.Assets
  alias Brando.Captions
  alias Brando.Images.ConfigResolver
  alias Brando.Images.Operations.Sizing
  alias Brando.Utils
  alias Brando.Villain.InertLiquid

  @placeholders [
    :svg,
    :dominant_color,
    :dominant_color_faded,
    "svg",
    "dominant_color",
    "dominant_color_faded"
  ]

  @doc """
  Outputs a `picture` tag with source, img and a noscript fallback

  `src` is an image, an image var or a gallery object (its image is rendered).

  A `srcset` pairs size keys with width descriptors, such as `{"large", "1400w"}`.
  A size is never made wider than its original, so where the image's width and
  height are known each `w` descriptor is lowered to the width the size's file
  really has (see `Brando.Images.Size`), and of candidates that end up equally
  wide only the one declared smallest is kept. A 600 pixel wide original with
  sizes of 400, 700, 1100 and 1400 renders `400w` and a single `600w`.

  ## Options:

    * `lazyload` - whether to lazyload picture or not
    * `prefix` - string to prefix to the image's url. I.e. `prefix: media_url()`
    * `picture_class` - class added to the picture root element
    * `picture_attrs` - list of attributes to add to picture element. I.e picture_attrs: [data_test: true]
    * `placeholder` - for lazyloading.
      - :svg for svg placeholder
      - :dominant_color
      - :dominant_color_faded for dominant color at low opacity (0x11, about 0.07),
        unless `placeholder_opacity` or the site's `faded_placeholder_opacity` sets one
      - :micro for blur-up
      - :none for nothing
    * `placeholder_opacity` - the strength of `:dominant_color_faded`, from 0 to 1.
      Overrides `config :brando, Brando.Images, faded_placeholder_opacity: 0.25`
      for this call; does nothing with any other placeholder.
    * `img_class` - class added to the img element. I.e img_class: "img-fluid"
    * `img_attrs` - list of attributes to add to img element. I.e img_attrs: [data_test: true]
    * `cache` - key to cache by, i.e `cache: schema.updated_at`
    * `fetchpriority` - set to "high" for high fetch priority
    * `overlay` - adds a `div class="overlay"` element to the picture.
    * `moonwalk` - set moonwalk attr
    * `media_queries` - list of media queries to add to source.
       I.e `media_queries: [{"(min-width: 0px) and (max-width: 760px)", [{"mobile", "700w"}]}]`
    * `sizes` - set to "auto" for adding `data-sizes="auto"` which Jupiter parses and updates to image's size.
       You can also set as a list of sizes: `["30vw"]`
    * `srcset` - if you want to use the srcset attribute. Set in the form of `{module, field}`.
      I.e `srcset: {Brando.Users.User, :avatar}`

      Or with a key:
      I.e `srcset: {Brando.Users.User, :avatar, :cropped_key}`

      Or with a string:
      I.e `srcset: "Brando.Users.User:avatar.cropped"`

      You can also reference a config struct:
      I.e `srcset: image_series.cfg`

      Or supply a srcset directly:
        srcset: [
          {"small", "300w"},
          {"medium", "582w"},
          {"large", "936w"},
          {"xlarge", "1200w"}
        ]

      Or a list of srcsets to generate multiple source elements:

  """
  def picture(%{src: nil} = assigns) do
    ~H||
  end

  def picture(%{src: %Ecto.Association.NotLoaded{__field__: field, __owner__: owner}} = assigns) do
    assigns =
      assigns
      |> assign(:field, field)
      |> assign(:owner, inspect(owner))

    ~H"""
    <div class="brando-unloaded-association">
      <code>
        Trying to call `picture` tag on an unloaded association: {@owner}.{@field}
      </code>
    </div>
    """
  end

  def picture(%{src: %Brando.Content.Var{type: :image} = var} = assigns) do
    assigns = assign(assigns, src: var.image)
    picture(assigns)
  end

  # A gallery loop yields gallery objects; render the object's image.
  def picture(%{src: %Brando.Galleries.GalleryObject{image: image}} = assigns) do
    assigns = assign(assigns, src: image)
    picture(assigns)
  end

  def picture(%{src: %{path: ""}} = assigns) do
    ~H""
  end

  def picture(%{src: %struct_type{} = image_struct, opts: opts} = assigns)
      when struct_type in [Brando.Images.Image, Brando.Villain.Blocks.PictureBlock.Data] do
    # An image's title/credits/alt are language → text maps. Block rendering
    # passes the entry's language; a request-time template falls back to the
    # request's locale, which `Brando.Plug.I18n` sets to the page language.
    image_struct =
      Brando.Images.resolve_texts(image_struct, Keyword.get(opts, :language) || Gettext.get_locale(Brando.Gettext))

    assigns = assign(assigns, :src, image_struct)

    initial_map = %{
      img: %{},
      picture: %{},
      figure: %{},
      source: %{},
      noscript_img: %{},
      mq_sources: [],
      opts: opts
    }

    attrs =
      initial_map
      |> add_original_type(image_struct)
      |> add_lazyload()
      |> add_sizes()
      |> add_type(image_struct)
      |> add_alt(image_struct)
      |> add_srcset(image_struct)
      |> add_mq(image_struct)
      |> add_dims(image_struct)
      |> add_src(image_struct)
      |> add_fetchpriority(image_struct)
      |> add_dominant_color(image_struct)
      |> add_focal(image_struct)
      |> add_extra_attrs()
      |> add_classes()
      |> add_moonwalk()

    lightbox_src = Map.get(attrs, :src)
    lightbox_srcset = Map.get(attrs.img, "data-srcset")

    assigns =
      assigns
      |> assign(:attrs, attrs)
      |> assign(:lightbox_src, lightbox_src)
      |> assign(:lightbox_srcset, lightbox_srcset)

    ~H"""
    <%= if @opts[:lightbox] do %>
      <.lightbox src={@lightbox_src} srcset={@lightbox_srcset}>
        <.picture_tag src={@src} opts={@opts} attrs={@attrs} />
      </.lightbox>
    <% else %>
      <.picture_tag src={@src} opts={@opts} attrs={@attrs} />
    <% end %>
    """
  end

  defp picture_tag(%{src: src, attrs: attrs, opts: opts} = assigns) do
    # A picture block with no title or credits passes `caption: ""`; that is no
    # caption, not an empty <figcaption>. `true` is the record's own text, an
    # editor's: printed as text or sanitized rich text. A caption the template
    # passes is the template's markup.
    caption =
      case Keyword.get(opts, :caption, false) do
        true -> src.title |> Captions.caption_html() |> InertLiquid.encode()
        caption -> caption
      end

    caption = if caption in [nil, ""], do: false, else: caption

    # An explicit `alt: nil` — which a picture block with no alt text passes —
    # must still reach the tag as "", marking the image decorative. `Keyword.get/3`
    # returns the stored nil rather than the default, and HEEx drops an attribute
    # whose value is nil, so the fallback img came out with no alt at all.
    noscript_alt = Keyword.get(attrs.opts, :alt) || Map.get(src, :alt) || ""
    overlay = Keyword.get(opts, :overlay, false)

    assigns =
      assigns
      |> assign(:caption, caption)
      |> assign(:overlay, overlay)
      |> assign(:noscript_alt, noscript_alt)

    ~H"""
    <figure {@attrs.figure}>
      <picture {@attrs.picture}>
        <div :if={@overlay} class="overlay" />
        <.mq_sources mqs={@attrs.mq_sources} />
        <.source_tags src={@src} attrs={@attrs} />
        <img {@attrs.img} />
        <.noscript_tag attrs={@attrs.noscript_img} alt={@noscript_alt} />
      </picture>
      <.figcaption_tag :if={@caption} caption={@caption} />
    </figure>
    """
  end

  defp mq_sources(assigns) do
    ~H"""
    <source :for={{media, srcset} <- @mqs} :key={media} media={media} srcset={srcset} />
    """
  end

  defp source_tags(%{src: %{formats: nil}, attrs: attrs} = assigns) do
    # if all source attrs are false (except type, which we don't care about)
    # drop the source tag
    if Enum.all?(Map.delete(attrs.source, "type"), fn {_k, v} -> v == false end) do
      ~H||
    else
      ~H|<source {@attrs.source} />|
    end
  end

  defp source_tags(%{src: %{formats: formats}, attrs: attrs} = assigns) do
    # if all source attrs are false (except type, which we don't care about)
    # drop the source tag
    if Enum.all?(Map.delete(attrs.source, "type"), fn {_k, v} -> v == false end) do
      ~H||
    else
      sizes_format = List.first(formats)
      assigns = assign(assigns, :sizes_format, sizes_format)

      ~H"""
      <.source_tag
        :for={format <- Enum.reverse(@src.formats)}
        :key={format}
        format={format}
        original_format={@sizes_format}
        source={@attrs.source}
      />
      """
    end
  end

  defp source_tag(%{format: format, original_format: format} = assigns) do
    ~H"""
    <source {@source} />
    """
  end

  defp source_tag(%{format: format, source: source} = assigns) do
    assigns = assign(assigns, :replaced_source, replace_attrs(source, format))

    ~H"""
    <source {@replaced_source} />
    """
  end

  defp figcaption_tag(assigns) do
    ~H"""
    <figcaption>{Phoenix.HTML.raw(@caption)}</figcaption>
    """
  end

  defp noscript_tag(assigns) do
    ~H"""
    <noscript><img alt={@alt} {@attrs} /></noscript>
    """
  end

  defp lightbox(assigns) do
    ~H"""
    <a href={@src} data-srcset={@srcset} data-lightbox={@src}>
      {render_slot(@inner_block)}
    </a>
    """
  end

  defp replace_attrs(source_attrs, format) do
    Enum.map(source_attrs, fn
      {"data-srcset", v} -> {"data-srcset", suffix_srcs(v, ".#{format}")}
      {"srcset", v} -> {"srcset", suffix_srcs(v, ".#{format}")}
      {"type", _} -> {"type", MIME.type(to_string(format))}
      {k, v} -> {k, v}
    end)
  end

  defp suffix_srcs(false, _), do: false

  defp suffix_srcs(srcs, suffix), do: String.replace(srcs, ~r/\.(?:jpe?g|png|avif|webp|gif)(?=[?#,\s]|$)/i, suffix)

  defp add_alt(attrs, image_struct) do
    alt = Keyword.get(attrs.opts, :alt, Map.get(image_struct, :alt))
    put_in(attrs, [:img, "alt"], alt || "")
  end

  defp add_lazyload(attrs) do
    attrs = Map.put(attrs, :lazyload, Keyword.get(attrs.opts, :lazyload, false))

    # We want width and height keys when we lazyload
    if attrs.lazyload do
      put_in(attrs.opts, Keyword.merge(attrs.opts, width: true, height: true))
    else
      attrs
    end
  end

  defp add_classes(%{lazyload: lazyload} = attrs) do
    img_class = Keyword.get(attrs.opts, :img_class, false)
    picture_class = Keyword.get(attrs.opts, :picture_class, false)

    attrs
    |> put_in([:picture, "class"], picture_class)
    |> put_in([:img, "class"], img_class)
    |> put_in(
      [:img, "data-ll-image"],
      lazyload && !Map.get(attrs.picture, "data-ll-srcset", false)
    )
    |> put_in(
      [:img, "data-ll-srcset-image"],
      lazyload && Map.get(attrs.picture, "data-ll-srcset", false)
    )
  end

  # 50/50 is CSS's own initial value for `object-position`, so writing it out said
  # nothing and cost an inline style on every image. Worse, an inline declaration
  # beats a stylesheet: a rule positioning an image somewhere other than centre
  # was overridden back to centre by a focal point the editor never set.
  #
  # The attribute now appears only when it carries a real focal point.
  defp add_focal(attrs, image_struct) do
    case Map.get(image_struct, :focal) do
      %{x: 50, y: 50} -> attrs
      %{x: x, y: y} -> put_in(attrs, [:img, "style"], "object-position: #{x}% #{y}%;")
      _ -> attrs
    end
  end

  defp add_extra_attrs(attrs) do
    img_attrs = Keyword.get(attrs.opts, :img_attrs, %{})
    picture_attrs = Keyword.get(attrs.opts, :picture_attrs, %{})

    attrs =
      Enum.reduce(img_attrs, attrs, fn {k, v}, acc ->
        put_in(acc, [:img, String.replace(to_string(k), "_", "-")], v)
      end)

    Enum.reduce(picture_attrs, attrs, fn {k, v}, acc ->
      put_in(acc, [:picture, String.replace(to_string(k), "_", "-")], v)
    end)
  end

  defp add_sizes(attrs) do
    {data_sizes, sizes} =
      case Keyword.get(attrs.opts, :sizes) do
        "auto" -> {"auto", false}
        nil -> {false, false}
        val -> {false, get_sizes(val)}
      end

    attrs
    |> put_in([:img, "sizes"], sizes)
    |> put_in([:img, "data-sizes"], data_sizes)
    |> put_in([:source, "sizes"], sizes)
  end

  def add_original_type(attrs, %{path: path} = img) do
    case Brando.Images.Utils.image_type(path) do
      {:error, ext} ->
        raise """

        Unknown image type [#{ext}]

        #{inspect(attrs, pretty: true)}

        #{inspect(img, pretty: true)}

        """

      type ->
        Map.put(attrs, :type, type)
    end
  end

  defp add_type(attrs, %{sizes: nil}), do: attrs
  defp add_type(attrs, %{sizes: sizes}) when sizes == %{}, do: attrs

  defp add_type(attrs, %{sizes: sizes}) do
    type =
      case sizes |> Map.values() |> List.first() |> Path.extname() do
        ".jpg" -> "image/jpeg"
        ".jpeg" -> "image/jpeg"
        ".png" -> "image/png"
        ".gif" -> "image/gif"
        ".webp" -> "image/webp"
        ".avif" -> "image/avif"
        _ -> nil
      end

    if type do
      put_in(attrs, [:source, "type"], type)
    else
      attrs
    end
  end

  defp add_type(attrs, _), do: attrs

  defp add_srcset(%{type: :svg} = attrs, _) do
    Map.put(attrs, :cropped_ratio, false)
  end

  defp add_srcset(%{lazyload: true} = attrs, image_struct) do
    placeholder = Keyword.get(attrs.opts, :placeholder, false)

    no_srcset_placeholder = srcset_placeholder?(placeholder)

    {cropped_ratio, srcset} =
      (Keyword.get(attrs.opts, :srcset) &&
         has_rendered_sizes?(image_struct) &&
         get_srcset(image_struct, attrs.opts[:srcset], attrs.opts)) ||
        {false, false}

    {_, placeholder_srcset} =
      (Keyword.get(attrs.opts, :srcset) &&
         has_rendered_sizes?(image_struct) &&
         get_srcset(image_struct, attrs.opts[:srcset], attrs.opts, placeholder)) ||
        {false, false}

    attrs
    |> Map.put(:cropped_ratio, cropped_ratio)
    |> put_in([:picture, "data-ll-srcset"], !!srcset)
    |> put_in([:img, "srcset"], if(no_srcset_placeholder, do: false, else: placeholder_srcset))
    |> put_in([:img, "data-ll-placeholder"], !!placeholder_srcset)
    |> put_in([:img, "data-srcset"], srcset)
    |> put_in([:source, "srcset"], if(no_srcset_placeholder, do: false, else: placeholder_srcset))
    |> put_in([:source, "data-srcset"], srcset)
  end

  defp add_srcset(%{lazyload: false} = attrs, image_struct) do
    {cropped_ratio, srcset} =
      (Keyword.get(attrs.opts, :srcset) &&
         has_rendered_sizes?(image_struct) &&
         get_srcset(image_struct, attrs.opts[:srcset], attrs.opts)) ||
        {false, false}

    attrs
    |> Map.put(:cropped_ratio, cropped_ratio)
    |> put_in([:img, "srcset"], srcset)
    |> put_in([:img, "data-srcset"], false)
    |> put_in([:source, "srcset"], srcset)
    |> put_in([:source, "data-srcset"], false)
  end

  defp srcset_placeholder?(:svg), do: true
  defp srcset_placeholder?(:dominant_color), do: true
  defp srcset_placeholder?(:dominant_color_faded), do: true
  defp srcset_placeholder?("svg"), do: true
  defp srcset_placeholder?("dominant_color"), do: true
  defp srcset_placeholder?("dominant_color_faded"), do: true
  defp srcset_placeholder?(false), do: true
  defp srcset_placeholder?(_), do: false

  defp add_mq(%{lazyload: _} = attrs, image_struct) do
    case (Keyword.get(attrs.opts, :media_queries) &&
            has_rendered_sizes?(image_struct) &&
            get_mq(image_struct, attrs.opts[:media_queries], attrs.opts)) ||
           false do
      false ->
        attrs

      mqs ->
        put_in(attrs, [:mq_sources], mqs)
    end
  end

  defp add_fetchpriority(attrs, image_struct) do
    if fetchpriority = Keyword.get(attrs.opts, :fetchpriority, false) do
      put_in(attrs, [:img, "fetchpriority"], fetchpriority)
    else
      if image_struct.fetchpriority in [:high, :low] do
        put_in(attrs, [:img, "fetchpriority"], image_struct.fetchpriority)
      else
        attrs
      end
    end
  end

  defp add_src(%{type: :svg, lazyload: true} = attrs, image_struct) do
    placeholder = Keyword.get(attrs.opts, :placeholder, false)
    src = Utils.img_url(image_struct, :original, attrs.opts)

    fallback =
      case placeholder do
        :svg -> svg_fallback(image_struct, 0.05, attrs.opts, attrs.cropped_ratio)
        "svg" -> svg_fallback(image_struct, 0.05, attrs.opts, attrs.cropped_ratio)
        :dominant_color -> svg_fallback(image_struct, 0, attrs.opts, attrs.cropped_ratio)
        "dominant_color" -> svg_fallback(image_struct, 0, attrs.opts, attrs.cropped_ratio)
        :dominant_color_faded -> svg_fallback(image_struct, 0, attrs.opts, attrs.cropped_ratio)
        "dominant_color_faded" -> svg_fallback(image_struct, 0, attrs.opts, attrs.cropped_ratio)
        false -> false
        _ -> Utils.img_url(image_struct, placeholder, attrs.opts)
      end

    attrs
    |> put_in([:img, "src"], fallback)
    |> put_in([:img, "data-src"], src)
    |> put_in([:noscript_img, "src"], src)
    |> Map.put(:src, src)
  end

  defp add_src(%{type: :svg, lazyload: false} = attrs, image_struct) do
    src = Utils.img_url(image_struct, :original, attrs.opts)

    attrs
    |> put_in([:img, "src"], src)
    |> put_in([:img, "data-src"], false)
    |> put_in([:noscript_img, "src"], src)
    |> Map.put(:src, src)
  end

  defp add_src(%{lazyload: true} = attrs, image_struct) do
    placeholder = Keyword.get(attrs.opts, :placeholder, false)

    key =
      attrs.opts
      |> Keyword.get(:key, :small)
      |> resolve_src_key(image_struct)

    src = Utils.img_url(image_struct, key, attrs.opts)

    fallback =
      case placeholder do
        pl when pl in [:svg, "svg"] ->
          svg_fallback(image_struct, 0.05, attrs.opts, attrs.cropped_ratio)

        pl when pl in [:dominant_color, "dominant_color", :dominant_color_faded, "dominant_color_faded"] ->
          svg_fallback(image_struct, 0, attrs.opts, attrs.cropped_ratio)

        false ->
          false

        _ ->
          placeholder
          |> resolve_src_key(image_struct)
          |> then(&Utils.img_url(image_struct, &1, attrs.opts))
      end

    attrs
    |> then(fn updated_attrs ->
      data_src =
        if Map.get(updated_attrs.picture, "data-ll-srcset", false) do
          (placeholder == :micro && src) || fallback
        else
          src
        end

      put_in(updated_attrs, [:img, "data-src"], data_src)
    end)
    |> put_in([:img, "src"], fallback)
    |> put_in([:noscript_img, "src"], src)
    |> Map.put(:src, src)
  end

  defp add_src(%{lazyload: false} = attrs, image_struct) do
    key =
      attrs.opts
      |> Keyword.get(:key, :largest)
      |> resolve_src_key(image_struct)

    src = Utils.img_url(image_struct, key, attrs.opts)

    attrs
    |> put_in([:img, "src"], src)
    |> put_in([:img, "data-src"], false)
    |> put_in([:noscript_img, "src"], src)
    |> Map.put(:src, src)
  end

  defp add_dominant_color(attrs, image_struct) do
    case Keyword.get(attrs.opts, :placeholder) do
      pl when pl in [:dominant_color, "dominant_color"] ->
        apply_dominant_color(attrs, image_struct.dominant_color, "")

      pl when pl in [:dominant_color_faded, "dominant_color_faded"] ->
        apply_dominant_color(attrs, image_struct.dominant_color, faded_alpha(attrs.opts))

      _ ->
        attrs
    end
  end

  defp apply_dominant_color(attrs, dominant_color, alpha) do
    color = normalize_color(dominant_color, alpha)
    style = "background-color: #{color}"

    attrs
    |> put_in([:picture, "style"], style)
    |> put_in([:figure, "data-placeholder"], "dominant_color")
  end

  defp normalize_color(nil, _alpha), do: "transparent"
  defp normalize_color("transparent", _alpha), do: "transparent"
  defp normalize_color(color, alpha), do: color <> alpha

  # The call's `placeholder_opacity`, else the site's `faded_placeholder_opacity`,
  # as a hex alpha. A value that is not a number is passed over, and with
  # neither set the alpha is 0x11 (about 7 %).
  defp faded_alpha(opts) do
    site_opacity = Brando.config(Brando.Images)[:faded_placeholder_opacity]

    case Enum.find([opts[:placeholder_opacity], site_opacity], &is_number/1) do
      nil ->
        "11"

      opacity ->
        opacity
        |> max(0)
        |> min(1)
        |> Kernel.*(255)
        |> round()
        |> Integer.to_string(16)
        |> String.pad_leading(2, "0")
    end
  end

  defp resolve_src_key(nil, _image_struct), do: :original
  defp resolve_src_key(:original, _image_struct), do: :original
  defp resolve_src_key("original", _image_struct), do: :original

  defp resolve_src_key(requested_key, image_struct) do
    if has_rendered_sizes?(image_struct) do
      requested_key
    else
      :original
    end
  end

  defp has_rendered_sizes?(%{sizes: sizes}) when is_map(sizes), do: map_size(sizes) > 0
  defp has_rendered_sizes?(_), do: false

  defp add_dims(%{cropped_ratio: false} = attrs, image_struct) do
    img_width = Map.get(image_struct, :width)
    img_height = Map.get(image_struct, :height)

    width =
      case Keyword.fetch(attrs.opts, :width) do
        :error -> false
        {:ok, true} -> Map.get(image_struct, :width)
        {:ok, width} -> width
      end

    height =
      case Keyword.fetch(attrs.opts, :height) do
        :error -> false
        {:ok, true} -> Map.get(image_struct, :height)
        {:ok, height} -> height
      end

    orientation = Brando.Images.get_image_orientation(img_width, img_height)

    attrs
    |> put_in([:img, "width"], width)
    |> put_in([:img, "height"], height)
    |> put_in([:figure, "data-orientation"], orientation)
    |> put_in([:picture, "data-orientation"], orientation)
  end

  defp add_dims(%{cropped_ratio: cropped_ratio} = attrs, image_struct) do
    img_width = Map.get(image_struct, :width)
    img_height = Map.get(image_struct, :height)

    width =
      case img_width do
        nil -> false
        width -> width
      end

    height =
      case img_height do
        nil -> false
        _ -> round(width / cropped_ratio)
      end

    orientation = Brando.Images.get_image_orientation(width, height)

    attrs
    |> put_in([:img, "width"], width)
    |> put_in([:img, "height"], height)
    |> put_in([:picture, "data-orientation"], orientation)
  end

  defp add_moonwalk(attrs) do
    moonwalk = Keyword.get(attrs.opts, :moonwalk, false)
    put_in(attrs, [:figure, "data-moonwalk"], moonwalk)
  end

  def svg_fallback(image_field, opacity \\ 0, attrs \\ [], cropped_ratio \\ false) do
    width =
      case Keyword.fetch(attrs, :width) do
        :error ->
          Map.get(image_field, :width, 0)

        {:ok, true} ->
          Map.get(image_field, :width, 0)

        {:ok, width} ->
          width
      end

    height =
      case Keyword.fetch(attrs, :height) do
        :error ->
          Map.get(image_field, :height, 0)

        {:ok, true} ->
          Map.get(image_field, :height, 0)

        {:ok, height} ->
          height
      end

    height =
      if cropped_ratio do
        round(width / cropped_ratio)
      else
        height
      end

    "data:image/svg+xml;charset=utf-8,%3Csvg%20xmlns%3D%27http%3A%2F%2Fwww.w3.org%2F2000%2Fsvg" <>
      "%27%20width%3D%27#{width}%27%20height%3D%27#{height}%27" <>
      "%20style%3D%27background%3Argba%280%2C0%2C0%2C#{opacity}%29%27%2F%3E"
  end

  @doc """
  Get sizes from image config
  """
  def get_sizes(nil), do: nil
  def get_sizes(sizes) when is_list(sizes), do: Enum.join(sizes, ", ")

  def get_sizes(_), do: raise(ArgumentError, message: ~s<sizes key must be a list: ["(min-width: 36em) 33.3vw", "100vw"]>)

  @doc """
  Get just the srcset
  """
  def get_srcset!(image_field, srcset, opts, placeholder \\ false) do
    {_, srcset} = get_srcset(image_field, srcset, opts, placeholder)
    srcset
  end

  @doc """
  Get srcset from image config
  """
  def get_srcset(image_field, cfg, opts, placeholder \\ false)
  def get_srcset(_, nil, _, _), do: {false, nil}

  def get_srcset(image_field, "default", opts, placeholder) do
    default_config = Brando.config(Brando.Images)[:default_config]
    get_srcset(image_field, default_config.srcset, opts, placeholder)
  end

  def get_srcset(image_field, srcset, opts, placeholder) when is_binary(srcset) do
    [module_string, field_string] = String.split(srcset, ":")
    # A template's `srcset` filter names it: no atom from template text
    module = Brando.Utils.existing_module(module_string) || raise(ArgumentError, "unknown srcset module #{module_string}")

    case String.split(field_string, ".") do
      [field, key] ->
        get_srcset(
          image_field,
          {module, String.to_existing_atom(field), String.to_existing_atom(key)},
          opts,
          placeholder
        )

      [field] ->
        get_srcset(image_field, {module, String.to_existing_atom(field)}, opts, placeholder)
    end
  end

  def get_srcset(image_field, {mod, field}, opts, placeholder) do
    cfg = srcset_image_config(mod, field)

    if !Map.get(cfg, :srcset) do
      raise ArgumentError,
        message: "no `:srcset` key set in #{inspect(mod)}'s #{inspect(field)} image config"
    end

    {cropped_ratio, list} =
      case cfg.srcset do
        %{default: list} ->
          {check_cropped(cfg, :default), list}

        list when is_list(list) ->
          {false, list}
      end

    {cropped_ratio, candidates(image_field, list, cfg.sizes, opts, placeholder)}
  end

  # this is for srcsets with keys:
  #
  # srcset: %{
  #   regular: [
  #     {"small", "700w"},
  #     {"medium", "1100w"},
  #     {"large", "1700w"},
  #     {"xlarge", "2100w"}
  #   ],
  #   cropped: [
  #     {"small_crop", "700w"},
  #     {"medium_crop", "1100w"}
  #   ]
  # }
  def get_srcset(image_field, {mod, field, key}, opts, placeholder) do
    cfg = srcset_image_config(mod, field)

    if !cfg.srcset do
      raise ArgumentError,
        message: "no `:srcset` key set in #{inspect(mod)}'s #{inspect(field)} image config"
    end

    if !Map.get(cfg.srcset, key) do
      raise ArgumentError,
        message: "no `#{inspect(key)}` key set in #{inspect(mod)}'s #{inspect(field)} srcset config"
    end

    # check if it is cropped
    cropped_ratio = check_cropped(cfg, key)

    {cropped_ratio, candidates(image_field, Map.get(cfg.srcset, key), cfg.sizes, opts, placeholder)}
  end

  def get_srcset(image_field, %Brando.Type.ImageConfig{} = cfg, opts, placeholder) do
    if !cfg.srcset do
      raise ArgumentError, message: "no `:srcset` key set in supplied image config"
    end

    {cropped_ratio, srcset} =
      case cfg.srcset do
        %{default: list} ->
          {check_cropped(cfg, :default), list}

        %{} = map ->
          if Enum.any?(Map.values(map), &is_list/1) do
            # keyed without a `default` key — raise with the bare map clause's message
            get_srcset(image_field, map, opts, placeholder)
          else
            {false, sort_srcset(map)}
          end

        list ->
          {false, list}
      end

    {cropped_ratio, candidates(image_field, srcset, cfg.sizes, opts, placeholder)}
  end

  # a keyed srcset map, without a key. try to get default
  def get_srcset(image_field, %{default: srcset}, opts, placeholder) do
    get_srcset(image_field, srcset, opts, placeholder)
  end

  def get_srcset(_, srcset, _, _) when is_map(srcset) do
    raise """
    Trying to get srcset from a keyed srcset with no key given and no `default` key in srcset

    #{inspect(srcset, pretty: true)}
    """
  end

  def get_srcset(image_field, :default, opts, placeholder) do
    default_config = Brando.config(Brando.Images)[:default_config]
    get_srcset(image_field, default_config.srcset, opts, placeholder)
  end

  def get_srcset(image_field, srcset, opts, placeholder) do
    {false, candidates(image_field, srcset, nil, opts, placeholder)}
  end

  # "url descriptor, …" for `srcset`. `sizes` are the config's that the size
  # keys belong to, or nil for the image's own.
  defp candidates(image_field, srcset, sizes, opts, placeholder) do
    image_field
    |> fit_descriptors(srcset, sizes)
    |> Enum.map_join(", ", fn {key, descriptor} ->
      path = Utils.img_url(image_field, (placeholder not in @placeholders && placeholder) || key, opts)
      "#{encode_candidate_url(path)} #{descriptor}"
    end)
  end

  # A `w` descriptor says how wide a candidate's file is, but it is written
  # in the config, and a size is never made wider than its original: for a
  # 600 pixel wide original, "1400" is 600 wide too. Where the image's
  # dimensions are known, each descriptor is lowered to the width processing
  # gives its size, and of candidates that end up equally wide only the one
  # declared smallest is kept. Otherwise the descriptors are left as written.
  defp fit_descriptors(image_field, srcset, sizes) do
    case known_dimensions(image_field) do
      nil ->
        Enum.to_list(srcset)

      dimensions ->
        sizes = sizes || image_sizes(image_field)

        fitted =
          srcset
          |> Enum.with_index()
          |> Enum.map(fn {{key, descriptor}, index} ->
            {index, key, descriptor, fit_descriptor(descriptor, size_config(sizes, key), dimensions)}
          end)

        kept =
          fitted
          |> Enum.group_by(&elem(&1, 3))
          |> Enum.map(fn {_descriptor, same} ->
            same |> Enum.min_by(&{declared_width(elem(&1, 2)), elem(&1, 0)}) |> elem(0)
          end)
          |> MapSet.new()

        for {index, key, _declared, descriptor} <- fitted, index in kept, do: {key, descriptor}
    end
  end

  defp fit_descriptor(descriptor, size_config, dimensions) when is_map(size_config) do
    with declared when is_integer(declared) <- declared_width(descriptor),
         width when is_integer(width) <- processed_width(size_config, dimensions) do
      "#{min(declared, width)}w"
    else
      _ -> descriptor
    end
  end

  defp fit_descriptor(descriptor, _size_config, _dimensions), do: descriptor

  # A config given straight to the tag isn't checked like a Blueprint's; one
  # processing couldn't read leaves its descriptor as written.
  defp processed_width(size_config, dimensions) do
    size_config |> Sizing.processed_dimensions(dimensions) |> elem(0)
  rescue
    _error -> nil
  end

  defp declared_width(descriptor) when is_binary(descriptor) do
    case Integer.parse(descriptor) do
      {width, "w"} -> width
      _other -> nil
    end
  end

  defp declared_width(_descriptor), do: nil

  defp known_dimensions(%{width: width, height: height})
       when is_integer(width) and is_integer(height) and width > 0 and height > 0,
       do: {width, height}

  defp known_dimensions(_image_field), do: nil

  # The sizes of the config the image was processed with.
  defp image_sizes(image_field) do
    case ConfigResolver.get(image_field) do
      {:ok, %{sizes: sizes}} when is_map(sizes) -> sizes
      _other -> %{}
    end
  end

  defp size_config(sizes, key) when is_map(sizes), do: Map.get(sizes, to_string(key))
  defp size_config(_sizes, _key), do: nil

  # A `:gallery` asset carries one config per media type — `%{image: .., video: ..}` —
  # so the image config has to be unwrapped before looking for `:srcset`. Every
  # other asset type stores its typed config directly.
  defp srcset_image_config(mod, field) do
    case Assets.__asset_opts__(mod, field) do
      %{cfg: %{image: image_cfg}} -> image_cfg
      %{cfg: cfg} -> cfg
    end
  end

  defp check_cropped(%{sizes: sizes, srcset: srcset}, key) do
    cropped_srcset = Map.get(srcset, key)

    cfg_key_to_check =
      cropped_srcset
      |> List.last()
      |> elem(0)

    size = Map.get(sizes, cfg_key_to_check)

    if Map.get(size, "crop") do
      calc_ratio(size)
    else
      false
    end
  end

  defp calc_ratio(%{"ratio" => ratio}) do
    [w, h] =
      ratio
      |> String.split("/")
      |> Enum.map(&String.to_integer/1)

    Kernel./(w, h)
  end

  # A trailing `>` (`400x400>`) doesn't change the ratio, so strip it, and any
  # flag from before configs were checked for them. A geometry without both
  # dimensions has no ratio to report.
  defp calc_ratio(%{"size" => size}) do
    size
    |> String.replace(~r/[^\dx]/, "")
    |> String.split("x")
    |> Enum.map(&Integer.parse/1)
    |> case do
      [{w, ""}, {h, ""}] when h > 0 -> w / h
      _ -> false
    end
  end

  def get_mq(image_field, mq, opts) do
    for {media_query, srcsets} <- mq do
      {media_query, candidates(image_field, srcsets, nil, opts, false)}
    end
  end

  # `srcset` separates a candidate URL from its descriptor with whitespace, and
  # separates candidates from each other with commas. An unencoded space or
  # comma in a filename therefore truncates the URL and invalidates the entire
  # candidate list, so the browser renders no image at all — silently, with no
  # console error. `URI.encode/1` leaves reserved URL characters (`/`, `:`, …)
  # intact so prefixed CDN urls survive, but it also leaves the comma, which
  # has to be escaped separately here.
  defp encode_candidate_url(path) when is_binary(path) do
    path
    |> URI.encode()
    |> String.replace(",", "%2C")
  end

  defp encode_candidate_url(path), do: path

  defp sort_srcset(map) when is_map(map) do
    map
    |> Map.to_list()
    |> Enum.sort(fn {_k1, s1}, {_k2, s2} ->
      t1 =
        s1
        |> String.replace("w", "")
        |> String.replace("h", "")
        |> String.replace("wv", "")
        |> String.replace("hv", "")
        |> String.to_integer()

      t2 =
        s2
        |> String.replace("w", "")
        |> String.replace("h", "")
        |> String.replace("wv", "")
        |> String.replace("hv", "")
        |> String.to_integer()

      t1 > t2
    end)
  end
end
