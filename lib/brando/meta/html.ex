defmodule Brando.Meta.HTML do
  @moduledoc """
  HTML functions for dealing with meta
  """
  import Brando.Plug.HTML
  import Phoenix.Component

  alias Brando.Cache
  alias Brando.Utils

  @type conn :: Plug.Conn.t()

  @max_meta_description_length 155
  @max_meta_title_length 60

  @doc """
  Renders a <meta> tag
  """
  def meta_tag(%{key: "og:" <> _og_property, value: _value} = assigns) do
    ~H"""
    <meta property={@key} content={@value} />
    """
  end

  def meta_tag(%{key: _key, value: _value} = assigns) do
    ~H"""
    <meta name={@key} content={@value} />
    """
  end

  @doc """
  Renders all meta/opengraph
  """
  @spec render_meta(map) :: any
  def render_meta(%{conn: %{assigns: %{language: language}} = conn} = assigns) do
    seo = Brando.Cache.SEO.get(language)

    metas =
      conn
      |> put_sourced_metas(language, seo)
      |> maybe_put_meta_image()
      |> maybe_add_see_also()
      |> put_robots_meta()
      |> put_x_card()
      |> drop_blank_metas()
      |> get_meta()

    assigns = assign(assigns, :metas, metas)

    ~H"""
    <.meta_tag :for={{key, value} <- @metas} :key={key} key={key} value={value} />
    """
  end

  # we might have malformed or invalid requests without `language` set
  # just return an empty string in that case
  def render_meta(assigns) do
    ~H""
  end

  @doc """
  The title, description and image keys `render_meta/1` gives a page that set
  `metas`, for the identity and SEO settings of `language`, the `twitter:*`
  ones X reads included: each the page's, else the identity's custom meta,
  else the SEO settings' fallback.

  An image URL is the one the head writes. An image record stays the record,
  where the head writes the URL of its `:largest` size.
  """
  @spec shared_metas([{String.t(), term()}], String.t()) :: %{String.t() => term()}
  def shared_metas(metas, language) do
    conn =
      put_sourced_metas(
        %Plug.Conn{assigns: %{language: language}, private: %{brando_meta: metas}},
        language,
        Brando.Cache.SEO.get(language)
      )

    conn = if is_binary(get_meta(conn, "og:image")), do: maybe_put_meta_image(conn), else: conn

    conn
    |> put_x_card()
    |> get_meta()
    |> Enum.reduce(%{}, fn {key, value}, acc -> Map.put_new(acc, key, value) end)
    |> Map.take(~w(title og:title description og:description og:image twitter:title twitter:image))
  end

  @doc """
  The URL the head shares for an image URL: one without a scheme gets the
  site's host in front.
  """
  @spec image_url(String.t()) :: String.t()
  def image_url(url) when is_binary(url) do
    if String.contains?(url, "://"), do: url, else: Utils.hostname(url)
  end

  # Each key from its source: the page, then the identity's custom metas,
  # then the fallbacks.
  defp put_sourced_metas(conn, language, seo) do
    conn
    |> drop_blank_metas()
    |> put_custom_metas()
    |> put_meta_if_missing("title", seo.fallback_meta_title)
    |> put_meta_if_missing("og:title", seo.fallback_meta_title)
    |> put_meta_if_missing("og:site_name", Brando.Sites.site_name(language))
    |> put_meta_if_missing("og:type", "website")
    |> put_request_locale(language)
    |> maybe_put_og_url()
    |> maybe_put_meta_description(seo.fallback_meta_description)
    |> put_present_meta_if_missing("og:image", seo.fallback_meta_image)
  end

  # X reads its own `twitter:*` tags and falls back to Open Graph for only
  # some of them, so they are written out from the Open Graph values. Tags set
  # by the page or the identity's custom metas win.
  defp put_x_card(conn) do
    image = get_meta(conn, "og:image")

    conn
    |> put_meta_if_missing("twitter:card", if(image, do: "summary_large_image", else: "summary"))
    |> put_present_meta_if_missing("twitter:title", get_meta(conn, "og:title"))
    |> put_present_meta_if_missing("twitter:description", get_meta(conn, "og:description"))
    |> put_present_meta_if_missing("twitter:image", image)
    |> put_present_meta_if_missing("twitter:site", x_handle(conn))
  end

  # The entry's snippet limits join any robots directives the page or the
  # identity's custom metas already set, in one tag.
  defp put_robots_meta(conn) do
    case get_robots(conn) do
      [] ->
        conn

      directives ->
        existing = for {"robots", value} <- get_meta(conn), do: value
        put_meta(conn, "robots", Enum.join(existing ++ directives, ", "), replace: true)
    end
  end

  defp put_present_meta_if_missing(conn, key, value) do
    if blank?(value), do: conn, else: put_meta_if_missing(conn, key, value)
  end

  # A tag without content says nothing. Dropped before the fallbacks, a blank
  # value the page set counts as missing; dropped again after, so is a
  # fallback or an optional value that is blank.
  defp drop_blank_metas(conn) do
    Plug.Conn.put_private(conn, :brando_meta, Enum.reject(get_meta(conn), fn {_key, value} -> blank?(value) end))
  end

  defp blank?(nil), do: true
  defp blank?(value) when is_binary(value), do: String.trim(value) == ""
  defp blank?(_value), do: false

  @x_hosts ~w(x.com www.x.com twitter.com www.twitter.com mobile.twitter.com)
  @x_reserved_paths ~w(home i intent search share)

  # The site's handle, from an X profile among the identity's links.
  defp x_handle(%{assigns: %{language: language}}) do
    case Cache.Identity.get(language) do
      %{links: links} when is_list(links) -> Enum.find_value(links, &link_handle/1)
      _ -> nil
    end
  end

  defp link_handle(%{url: url}) when is_binary(url) do
    with %URI{host: host, path: path} when host in @x_hosts and is_binary(path) <- URI.parse(url),
         [handle | _] when handle not in @x_reserved_paths <- String.split(path, "/", trim: true) do
      "@" <> String.trim_leading(handle, "@")
    else
      _ -> nil
    end
  end

  defp link_handle(_link), do: nil

  defp maybe_add_see_also(%{assigns: %{language: language}} = conn) do
    case Cache.Identity.get(language) do
      %{links: []} ->
        conn

      %{links: links} ->
        Enum.reduce(links, conn, fn link, updated_conn ->
          put_meta(updated_conn, "og:see_also", link.url)
        end)

      _ ->
        conn
    end
  end

  # The request's language is the last resort for `og:locale`; a language
  # outside `encode_locale/1`'s table gets none.
  defp put_request_locale(conn, language) do
    put_present_meta_if_missing(conn, "og:locale", Brando.Blueprint.Value.encode_locale(language))
  end

  # `og:see_also` is a list: the page, the identity's links and its custom
  # metas all add to it.
  @additive_metas ["og:see_also"]

  # The identity's custom metas go between what the page set and Brando's
  # fallbacks, which only fill a key still missing. A key the page set keeps
  # the page's value, and a key a custom meta sets gets no fallback, so each
  # key has one tag. A blank custom meta counts as not set.
  #
  # `image`, `og:image` and its `og:image:*` details describe one image and
  # come from one source: the page's image, else the identity's custom
  # `og:image` with the details written beside it, else the fallback image.
  # A custom `twitter:image` stands back for a page's image too, so X shows
  # the image Open Graph does.
  defp put_custom_metas(%{assigns: %{language: language}} = conn) do
    page_keys = conn |> get_meta() |> MapSet.new(fn {key, _value} -> key end)

    case Cache.Identity.get(language) do
      %{metas: metas} when is_list(metas) ->
        metas = Enum.reject(metas, &blank?(&1.value))
        page_image? = "og:image" in page_keys
        image_source? = not page_image? and Enum.any?(metas, &(&1.key == "og:image"))

        metas
        |> Enum.reject(fn %{key: key} ->
          (key in page_keys and key not in @additive_metas) or (image_meta?(key) and not image_source?) or
            (key == "twitter:image" and page_image?)
        end)
        |> Enum.reduce(conn, &put_meta(&2, &1.key, &1.value))

      _ ->
        conn
    end
  end

  defp image_meta?(key), do: key in ["image", "og:image"] or String.starts_with?(key, "og:image:")

  # The canonical URL, or the page's own; a page without a URL (the 404
  # page) has none
  defp maybe_put_og_url(conn) do
    case get_canonical(conn) || page_url(conn) do
      nil -> conn
      url -> conn |> refresh_og_url(url) |> put_meta_if_missing("og:url", url)
    end
  end

  # An `og:url` a blueprint takes from `__meta__.current_url` holds the page's
  # URL as it was when `put_meta/3` ran. A helper called later may have set
  # another, so it is brought up to date, in its place
  defp refresh_og_url(conn, url) do
    earlier = conn.private[:brando_meta_urls] || []

    meta =
      Enum.map(conn.private[:brando_meta] || [], fn
        {"og:url", value} -> {"og:url", if(value in earlier, do: url, else: value)}
        other -> other
      end)

    Plug.Conn.put_private(conn, :brando_meta, meta)
  end

  # Each key is settled on its own: `description` falls back to the SEO
  # description, `og:description` to whatever `description` ended up as
  defp maybe_put_meta_description(conn, fallback_meta_description) do
    conn = put_present_meta_if_missing(conn, "description", fallback_meta_description)
    put_present_meta_if_missing(conn, "og:description", get_meta(conn, "description"))
  end

  # `og:image` is the page's, else a custom meta's, else the SEO fallback
  # image. `image` and the type and dimensions describe that image, unless
  # its source set them (see `put_custom_metas/1`).
  defp maybe_put_meta_image(conn) do
    case get_meta(conn, "og:image") do
      nil -> conn
      meta_image -> put_meta_image(conn, meta_image)
    end
  end

  defp put_meta_image(conn, meta_image) when is_binary(meta_image) do
    img = image_url(meta_image)

    conn
    |> put_meta_if_missing("image", img)
    |> put_meta("og:image", img, replace: true)
    |> put_present_meta_if_missing("og:image:type", image_type(meta_image))
  end

  defp put_meta_image(conn, meta_image) when is_map(meta_image) do
    # grab xlarge from img
    img_src = Utils.img_url(meta_image, :largest, prefix: Utils.media_url())
    img = Utils.hostname(img_src)

    conn
    |> put_meta_if_missing("image", img)
    |> put_meta("og:image", img, replace: true)
    |> put_present_meta_if_missing("og:image:type", image_type(meta_image.path))
    |> put_meta_if_missing("og:image:width", meta_image.width)
    |> put_meta_if_missing("og:image:height", meta_image.height)
  end

  # The type from the extension of the URL's path, so a query string is
  # left out; an extension MIME does not know gives no type.
  defp image_type(url) do
    extension =
      (URI.parse(url).path || "")
      |> Path.extname()
      |> String.trim_leading(".")
      |> String.downcase()

    if MIME.has_type?(extension), do: MIME.type(extension)
  end

  @doc """
  Get all `:brando_meta` keys from `conn.private`
  """
  def get_meta(conn) do
    conn.private[:brando_meta] || []
  end

  @doc """
  Get `key` from `:brando_meta` map in `conn.private`.
  """
  def get_meta(conn, key) do
    case List.keyfind(conn.private[:brando_meta], key, 0) do
      {_, value} -> value
      nil -> nil
    end
  end

  @doc """
  Try to wrangle some meta data out of `record`

  ### Options

      - `img_field`: The field we try to get the meta image from
      - `img_field_size`: The size key of image field
      - `title_field`: The field we extract the title from
      - `description_field`: The field we extract the description from
  """
  @spec put_record_meta(conn :: Plug.Conn.t(), record :: map, opts :: keyword) :: any
  def put_record_meta(conn, record, opts \\ []) do
    img_field = Keyword.get(opts, :img_field, :cover)
    img_field_size = Keyword.get(opts, :img_field_size, "xlarge")
    title_field = Keyword.get(opts, :title_field, :title)
    description_field = Keyword.get(opts, :description_field, :meta_description)

    meta_image =
      cond do
        Map.get(record, :meta_image) ->
          Enum.join(
            [
              Utils.host_and_media_url(),
              record.meta_image.sizes[img_field_size]
            ],
            "/"
          )

        Map.get(record, img_field) ->
          img = Map.get(record, img_field)

          Enum.join(
            [
              Utils.host_and_media_url(),
              img.sizes[img_field_size]
            ],
            "/"
          )

        true ->
          nil
      end

    title =
      record
      |> Map.get(title_field, nil)
      |> Brando.HTML.truncate(@max_meta_title_length)

    description =
      record
      |> Map.get(description_field)
      |> Brando.HTML.truncate(@max_meta_description_length)

    conn =
      conn
      |> put_meta("description", description)
      |> put_meta("og:description", description)

    conn =
      if meta_image do
        put_meta(conn, "og:image", meta_image)
      else
        conn
      end

    if title do
      conn
      |> put_meta("title", title)
      |> Brando.Plug.HTML.put_title(title)
    else
      conn
    end
  end
end
