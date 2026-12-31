# Images, files, and galleries

Brando stores media as asset records and lets content fields refer to them. The
asset browser helps editors reuse those records; the field or block drawer owns
the settings for that particular use. Upload completion and saving the content
entry are separate steps.

This walkthrough adds a cover, PDF, and mixed gallery to an existing
`MyApp.Catalog.Product` Blueprint. It assumes working [Blueprint forms](blueprint_forms.md),
a writable media directory, a running image-processing queue, and the consumer's
compiled admin assets. Run a [Blueprint migration](blueprint_migrations.md) after
adding the asset fields.

<!-- usage-rules:start topic="media" -->

## Configure a cover image

In the Blueprint's `assets` section:

```elixir
asset :cover, :image,
  cfg: %{
    upload_path: "images/products/covers",
    allowed_mimetypes: ["image/jpeg", "image/png", "image/webp"],
    size_limit: 10_000_000,
    random_filename: true,
    formats: [:original, :webp],
    default_size: "large",
    sizes: %{
      "thumb" => %{"size" => "400x400>", "crop" => true, "quality" => 80},
      "small" => %{"size" => "700", "quality" => 80},
      "large" => %{"size" => "1400", "quality" => 80}
    },
    srcset: %{default: [{"small", "700w"}, {"large", "1400w"}]}
  }
```

<!-- usage-rules:end -->

Add `input :cover, :image, label: t("Cover")` inside a form fieldset. Upload a
landscape image, wait for processing, select a focal point in the image editor,
and inspect the square thumbnail. `crop: true` uses the configured geometry and
focal point for the crop; an uncropped size preserves the source proportions.
Save the product and reopen it before checking the public page.

Brando processes images with `Brando.Images.Processor.Vix`, through the Image
library and libvips. It is the default `processor_module`:

```elixir
config :brando, Brando.Images, processor_module: Brando.Images.Processor.Vix
```

Test every configured format on the deployment platform. Size and MIME limits
apply to incoming uploads, while `formats` controls processed output. If libvips
cannot write a size or encode a format, processing fails and Brando does not
record the incomplete set. This applies to local storage and CDN delivery.
Vix replaces each local file only after that file has been written successfully.
[Versioned delivery](cdn.md#versioned-images-on-digitalocean-spaces) switches
the entire set of URLs together.

A raster image is also limited in pixels, counted as width × height (times
the frames of a GIF, which processing decodes whole):
libvips holds a decoded image at about 9 bytes a pixel, and a small file can
declare a very large image. Uploads, image editor crops, processing and the
content importer read the image's header and refuse one over the limit before
decoding it; an existing image over it keeps the sizes it has. The
default is 100 megapixels:

```elixir
config :brando, Brando.Images, max_pixels: 150_000_000
```
For SVG, use an explicitly allowed MIME type and inspect its rendering separately
from raster variants.

<!-- usage-rules:start topic="media" -->

To use application defaults instead, declare `cfg: :default` and configure
`default_config` under `Brando.Images`.

A size takes `"size"` (a geometry such as `"700"`, `"x400"` or `"400x400>"`),
`"quality"` (1–100), `"crop"` and `"ratio"` (`"3/2"`, needed when a cropped
size gives only a width or a height). Atom keys and `%Brando.Images.Size{}` work
too. A Blueprint's literal config is checked when it compiles: a mistyped key
such as `"crp"`, an unreadable geometry, or a `srcset` naming a size that isn't
in `sizes` fails the build with the field and the size it is about. It is
merged over `default_config` when it is read. A field with a `srcset` and no
`sizes` of its own takes its sizes from `default_config`; when that no longer
has a size the `srcset` names, the field is read without that entry, the log
says so once per field, and `mix brando.doctor` lists it under Image srcset
sizes. Configs from a function or `config_target` are checked when they are
first read.

An image keeps the `config_target` of the field it was uploaded for. When
that field is removed or renamed, the image renders with the default image
config, and the log says so once per target: `Images point at a field
MyApp.Article no longer has (image:MyApp.Article:gallery); they use the
default image config.` `mix brando.entries.resave` ends with the same line
per target with a count, and `mix brando.doctor --verbose` lists them under
Image configs.

`"700"` makes an image 700 pixels wide and `"x400"` 400 tall, the other side
following its proportions, for portraits and landscapes alike; `"700x400"`
fits it inside the box. No size is made larger than the original: from an
original 600 pixels wide, `"1400"` gives a 600-pixel file. A cropped size is
cut to exactly its geometry around the focal point, or, from an original
smaller than the geometry, to the largest part of it with the geometry's
proportions. A trailing `>` ("only shrink") is accepted and changes nothing.
The other ImageMagick flags fail the config with what to write instead:
`"crop" => true` for `^`, `"crop" => true` with a `"ratio"` for `!`, a width
in pixels for `%`, and nothing for `<`, since sizes only shrink. See
`Brando.Images.Size`.

A `srcset` names each size's width, as in `{"large", "1400w"}`. When the
image's width and height are known, a rendered `srcset` gives each size the
width its file really has, and lists sizes that end up equally wide once,
under the one declared smallest: a 600-pixel original with sizes of 400, 700,
1100 and 1400 renders `400w` and a single `600w`. Images are recorded upright
(turned by their EXIF orientation), as they are shown; ones uploaded before
0.55 get upright dimensions when they are next processed.

<!-- usage-rules:end -->

`sizes` replaces the default list rather than merging with it. To start from
the standard list (micro, thumb, small, medium, large and xlarge) instead of
copying it, name the preset, alone or with sizes to add or replace:

```elixir
asset :cover, :image,
  cfg: %{
    upload_path: "images/products/covers",
    sizes: {:standard, %{"hero" => %{"size" => "2400", "quality" => 80}}},
    srcset: %{default: [{"small", "700w"}, {"large", "1700w"}, {"hero", "2400w"}]}
  }
```

A declared `srcset` replaces the default `srcset`: a legacy flat one
(`%{"large" => "1700w"}`) always, and a keyed one when an image config has
its own `sizes`. A keyed `srcset` on the default sizes is merged key by key,
so `%{cropped: [...]}` alone keeps the default's `default:` list; so is a
gallery's, whose sizes merge over the default's. When a
config replaces `sizes` without its own `srcset`, the inherited default
`srcset` is dropped if it names sizes the config no longer has.

Changing size definitions does not regenerate existing images by itself. Each
processed image records a fingerprint of the sizes and formats it was made
with, and **Utilities → Image sizes** counts the images whose config has changed
since; **Recreate changed images** reprocesses only those. The row counts the
images as each one is recreated, and names any that could not be, with a link
to it. New uploads and edits go ahead of waiting bulk resizes. An edit that
replaces a queued resize keeps its priority and still counts towards the run.

The pages that show a recreated image then render again, so the site serves
its new sizes: this is the run's second step, "Updating pages", with a count
of its own. The result names both counts ("65 images recreated, 14 pages
updated"), and a page that could not be rendered fails the run. Both buttons
stay disabled until the last page is rendered, for every admin. When no
page has been rendered for 25 minutes (the render queue held up),
the run ends as failed and says how many pages are still waiting; their
renders stay queued and run when the queue does. Each page
renders once per run, however many of the run's images it shows; if the run
stops halfway, its pages render by themselves within 15 minutes.

Whenever an image is processed, from a run, the image editor's crop or a new
file, the entries that show it render again if processing changed anything
their markup reads from the image (its sizes, formats or dimensions, or the
config it was made with: a size whose width or crop ratio changed under the
same name keeps its path, but its `srcset` width and its crop do not). An
image that Recreate changed images adopts counts as changed too, and so does
a focal point saved, in the image editor or drawer or with
`Brando.Images.update_image/3`, and an image
whose CDN upload changes its URLs. [Background renders](block_editor.md#background-renders)
use saved references, so an unsaved selection does not trigger a refresh of
the entry being edited. [Local file cleanup](cdn.md#local-file-cleanup)
checks those renders before removing the fallback files.

The entries are those with it in a block's ref or variable, a page variable, a gallery they
show, or an asset field, and the entries that show such an entry through its
identifier or a datasource (a listing of projects showing each cover). A
global set's image is not followed: the pages that print it render again
when the global set is saved. Confirm the new size paths exist before rendering them. A requested size absent from `image.sizes`
is a configuration/processing error, not a fallback image.

### Images made before fingerprints

Images processed before Brando stored fingerprints (0.54 and earlier) have
none, and count as changed until they are either recreated or adopted.
Adopting checks an image's stored files against its current config, reading
only their headers, and records the config's fingerprint when they match:

```shell
mix brando.images.adopt --dry-run   # count only
mix brando.images.adopt             # record the ones that match
mix brando.images.adopt --verbose   # and say why the others differ
```

An image matches when its formats are the ones its config produces, its
sizes have exactly the config's size keys, every size exists in every format
in the media folder, and each size's pixel dimensions are what its geometry
gives for the original (scaled, or cropped), within a pixel. Files from the
processors of earlier versions match too, 0.55's development builds included.
Quality and other
encoder settings are not in a file's header and are not compared, nor is a
crop's focal point: if a config changed
only those, use **Recreate image sizes**. Images on the CDN without a local
copy (`keep_local_copy: false`) can't be checked: adopting leaves them as they
are, and recreating them fetches their originals back from the CDN.

Run it where the media is. When none of the images has a file under the
media folder (an empty or unmounted folder, or media never synced to this
machine), the task stops with `No image files found under <media path>`
instead of reporting every image as different: recreating them would need
the originals too. Only images kept in the media folder count here: those
on a CDN without a local copy are fetched from it when recreated. A single missing file is named with `--verbose`, as
`large: file missing: images/site/default/large/x.jpg`.

The task covers every environment of every active site. **Recreate changed images** adopts the same way before recreating, so
from the admin only the images that differ are recreated; it reports how many
of each. `mix brando.doctor` shows the split as a dry run, with how the images
differ: in formats or sizes (the config changed, so recreate them) or in their
files (missing, other dimensions). With no image files in the media folder,
the doctor and Utilities ask for the media rather than a recreate. See
`Brando.Images.Adoption`.

<!-- usage-rules:start topic="media" -->

## Render responsive images

Preload the asset in the controller's query or through the repo:

```elixir
entry = Brando.Repo.preload(entry, [:cover, :brochure])
```

Then render the cover:

```heex
<Brando.HTML.picture
  src={@entry.cover}
  opts={[
    prefix: Brando.Utils.media_url(),
    size: "large",
    srcset: {MyApp.Catalog.Product, :cover},
    sizes: ["(min-width: 70rem) 60vw", "100vw"],
    lazyload: false,
    fetchpriority: "high"
  ]}
/>
```

Use actual output-width descriptors in `srcset` and a `sizes` expression matching
the layout. Do not label a 700-pixel rendition `1400w`. For below-the-fold images,
`lazyload: true` and a supported placeholder use the consumer's Jupiter lazyload
integration; verify that integration before depending on deferred `data-srcset`
attributes. The example above works without that deferred-loading behavior.

<!-- usage-rules:end -->

The image's alt text is the default; `alt: "..."` overrides it for this placement,
and `alt: ""` marks a decorative image. An image's alt text, title and credits
are kept per content language: the component renders the request's language
(set by `Brando.Plug.I18n`), falling back to the default language. Pass
`language: "no"` to choose it. To read the text yourself, use
`Brando.Images.text(image, :alt, language)` — the fields hold maps of
language → text, not strings (`:i18n_string`; see
[Languages](i18n.md#translated-strings-in-one-field)). It returns that language's text, else the default language's,
else `nil`. `Brando.Images.resolve_texts(image, language)` replaces all three
maps with text in one step and leaves a placement's override strings alone;
call it once where the language is known, and nothing downstream sees a map.
For Liquid, `Brando.Villain.map_images(images, language)` maps images with
their texts resolved (the default language when `nil`).

Use a meaningful caption only when it adds information. `caption: true` uses
the image's title or the video's `caption`. Video refs and gallery videos use
the caption written for that placement first, then the video's own caption.
If both are empty, Brando omits the `<figcaption>`. The video's library title
stays available as `video.title`.

Brando escapes plain captions and keeps only the elements and attributes the
caption editor makes in rich text. A string passed as `caption` supplies an
explicit caption and is printed as HTML, so pass only your own markup, with
any stored value in it escaped.
A nil image renders nothing. An **unloaded** association renders a diagnostic:
fix the preload rather than hiding it with a CSS rule.

<!-- usage-rules:start topic="media" -->

A template in the database that prints an image text directly shows the raw
map. Add the `i18n` filter, which prints the page's language with the default
as fallback and leaves plain strings alone:

```liquid
{{ entry.cover.alt | i18n }}
```

`{% picture %}` needs nothing. `mix brando.check.image_texts` lists module,
container and menu templates that print `alt`, `title` or `credits` without
the filter, in every active site and environment. It changes nothing and
matches by name, so check each finding.

<!-- usage-rules:end -->

For a plain URL, use
`Brando.Utils.img_url(image, "large", prefix: Brando.Utils.media_url())`.
The helper honors the asset's CDN state and configuration; concatenating
`image.path` with a hostname does not handle size or CDN selection.

### Placeholders

`placeholder:` sets what a lazyloaded picture shows before its file has loaded:

| Placeholder | Shows |
| --- | --- |
| `:dominant_color` | the image's dominant colour as the picture's background |
| `:dominant_color_faded` | the dominant colour at low opacity |
| `:svg` | a faint grey SVG of the image's size |
| `:micro` | the `micro` size, for a blur-up |
| `:none` | nothing |

Picture and gallery blocks and module refs have the same choices in their
settings. The faded colour is drawn at an opacity of about 0.07 unless the
site sets another, from 0 to 1, for every faded placeholder, blocks and refs
included:

```elixir
config :brando, Brando.Images, faded_placeholder_opacity: 0.25
```

Blocks and module refs are rendered when their entry is saved, so entries
saved before the setting changed keep the old strength until they are
rendered again: `mix brando.entries.resave` does that for all of them.

One picture can set its own with `placeholder_opacity`, which wins over the
site's value:

```heex
<Brando.HTML.picture
  src={@entry.cover}
  opts={[lazyload: true, placeholder: :dominant_color_faded, placeholder_opacity: 0.4]}
/>
```

```liquid
{% picture entry.cover { lazyload: true, placeholder: 'dominant_color_faded', placeholder_opacity: 0.4 } %}
```

A value above 1 or below 0 counts as 1 or 0, and one that is not a number is
ignored. `placeholder_opacity` does nothing with another placeholder.

## Add a PDF download

In the same `assets` section:

```elixir
asset :brochure, :file,
  cfg: %{
    upload_path: "files/products/brochures",
    allowed_mimetypes: ["application/pdf"],
    size_limit: 20_000_000,
    random_filename: false,
    slugify_filename: true,
    overwrite: false,
    content_disposition: :attachment
  }
```

Add `input :brochure, :file, label: t("Brochure")`. Upload a PDF, save the product,
and reopen it. To render the preloaded asset:

```heex
<a :if={@entry.brochure}
   href={Brando.Utils.file_url(@entry.brochure, prefix: Brando.Utils.media_url())}>
  Download brochure ({Brando.Utils.human_size(@entry.brochure.filesize)})
</a>
```

Use the two-argument `file_url/2` form with a media prefix for local/CDN-aware
links. The one-argument helper builds a local media URL only. `content_disposition`
sets the object header during CDN upload; it does not change your local static
server's response headers. `:inline` requests browser display, such as an inline
PDF, while `:attachment` requests download.

**Selecting another file in a field** changes that field's association when the
entry is saved. **Replacing an asset's bytes** through the file browser keeps its
record, URL, metadata, folder, and existing references. The latter affects every
use of that asset. A failed replacement retains the original.
If a stable URL is cached outside Brando, refresh the CDN/browser cache after a
replacement; Brando cannot invalidate an arbitrary proxy automatically.

The file browser writes the new bytes over the old ones, at the same path, so
the old bytes are gone once it succeeds. **An image's file** is replaced by a
reviewed proposal from a connected tool (`replace_image_file`, see
[Connected AI tools](mcp.md)), with another library image's file. The image
keeps its record, focal point, texts, folder, config and references; its path,
dimensions, type and `content_hash` become the new file's, so its URLs change,
and its sizes are made again in the background. The image the file came from
is removed. Nothing is written over: the new file stays where it was uploaded
and the image points at it, and a failed approval leaves the image on its
previous file. That previous original and its sizes stay on disk, no longer
referenced (another environment of the site may still show them), until
`Brando.Media.OrphanCleanup` removes them, and for at least 24 hours from the
replacement: the replacement marks them changed, since the entries that show
the image link them until they are rendered again, and a visitor's cached page
longer. The cleanup only removes files from the media folder; what was
delivered to a CDN stays there. A replaced image file cannot be undone.

Removing an optional field association is not permanent deletion of the shared
asset. A `required: true` asset must remain present for a valid publishable entry.
A rejected MIME type or size should leave the previous selection in place; test
that state as well as the successful upload.

<!-- usage-rules:start topic="media" -->

## Add an ordered mixed gallery

A gallery has its own row and ordered `gallery_objects`; each object points to
an image or video and carries per-placement configuration. Configure the two
media types independently:

```elixir
asset :gallery, :gallery,
  cfg: %{
    image: %{
      upload_path: "images/products/gallery",
      size_limit: 12_000_000,
      sizes: %{"large" => %{"size" => "1400", "quality" => 80}},
      default_size: "large"
    },
    video: %{
      upload_path: "videos/products/gallery",
      allowed_mimetypes: ["video/mp4", "video/webm"],
      size_limit: 200_000_000,
      upload_strategy: :local
    }
  }
```

Unlike an image field, a gallery's `sizes` are merged into the default sizes
rather than replacing them: the gallery above keeps the default sizes and
changes `"large"`.

<!-- usage-rules:end -->

Add `input :gallery, :gallery, label: t("Gallery")`. Insert an image and a video,
change their order, edit their per-use metadata, and save/reopen the product.
A legacy flat gallery config is interpreted as image configuration; it does not
configure videos. Gallery block refs also expose `allowed_types` to limit the
picker to images, videos, or both. The picker adds an image or video to a gallery
once, and choosing it again takes it out; an upload always adds one. A gallery
that holds one more than once shows each placement as its own object, with its
own caption. For hosted/transcoded video, configure one of
the supported strategies in [Videos](videos.md); choosing a provider also requires
its credentials and webhook integration.

If your own code puts a picture into a gallery in the block editor, it may give
the new gallery object a `uid` (`Brando.Utils.generate_uid/0`): then two editors
can work on the picture before it is saved. One without gets its name when it is
saved.

<!-- usage-rules:start topic="media" -->

Preload and resolve the gallery before passing it to the template:

```elixir
entry = Brando.Repo.preload(entry,
  gallery: [gallery_objects: [:image, video: [:thumbnail, :file]]]
)
media = Brando.Villain.Parser.gallery_media(entry.gallery)
conn = Plug.Conn.assign(conn, :gallery_media, media)
```

<!-- usage-rules:end -->

```heex
<div :if={@gallery_media != []} class="product-gallery">
  <%= for {type, asset} <- @gallery_media do %>
    <%= case type do %>
      <% :image -> %>
        <Brando.HTML.picture src={asset}
          opts={[prefix: Brando.Utils.media_url(), size: "large", caption: true]} />
      <% :video -> %>
        <Brando.HTML.video video={asset} opts={[]} />
    <% end %>
  <% end %>
</div>
```

`gallery_media/1` returns ordered `{:image, image}` / `{:video, video}` pairs and
applies supported object overrides, including image title/alt/credits and video
caption/playback choices. Iterating raw join rows without applying those overrides
can show the shared asset's defaults instead of the editor's chosen values.
A nil or empty gallery produces an empty list; unloaded media is skipped, so a
surprisingly empty gallery is a reason to check preloads.

Gallery ownership matters when duplicating content. Use
`Brando.Galleries.duplicate_gallery(gallery.id, current_user.id)` for an independent
gallery: its join rows and configuration are copied while image/video assets are
reused. Reusing the original `gallery_id` shares the gallery itself. A context's
generated `duplicate_*` mutation already does this for the entry's gallery
assets and for galleries on block refs and vars. Verify that reordering a
duplicate does not reorder its source.

## Uploads over LiveView

If you enable WebSocket compression on `/live`, deploy the rebuilt admin
assets with the endpoint change. Repeated data, such as a log of identical
readings, can exceed the server's expansion limit in a single LiveView
chunk and disconnect the editor. When the browser negotiates
`permessage-deflate`, the admin sends potentially repetitive chunks in
smaller messages and waits for all their replies before advancing progress.
Uncompressed connections, direct bucket transfers and video providers keep
their usual upload paths.

Public LiveViews that share `/live` use the same endpoint settings, but
their own JavaScript client. Test their local uploads with repetitive files
before enabling compression. With Bandit's `max_inflate_ratio: 200`, one
option for a public form is `chunk_size: 2_000` in `allow_upload/3`. The
standard LiveView client waits a round trip per chunk, so check upload
times on a slow connection too. Keep the frame, fragmented message and
expansion limits in place.

## Uploads from a site's own forms

A form on the site itself — an application portal where visitors attach
images and a CV — uses `Brando.Uploads.Direct`, the admin's
browser-to-bucket transport without an admin user or the UploadManager.

Give the field a direct CDN config, and keep visitors' files out of the media
library with `hidden_folder`:

```elixir
asset :image, :image,
  cfg: %{
    upload_path: "images/submissions",
    allowed_mimetypes: ["image/jpeg"],
    size_limit: 3_000_000,
    sizes: %{"thumb" => %{"size" => "350x350>", "quality" => 85}},
    hidden_folder: "submissions",
    cdn: %Brando.CDN.Config{enabled: true, direct: true, bucket: "my-bucket",
      media_url: "https://my-bucket.ams3.cdn.digitaloceanspaces.com", s3: :default}
  }
```

Then, in a controller the site authorizes itself:

```elixir
# The browser names the file
{:ok, upload} =
  Brando.Uploads.Direct.presign(:image, "image:MyApp.Submissions.Photo:image", %{
    name: "photo.jpg", size: 1_234_567, type: "image/jpeg"
  })

# Hand upload.upload_url and upload.upload_headers to the browser, which
# PUTs the file; keep upload.ref, signed (Phoenix.Token), to know which
# entry the upload belongs to. The URL signs `size`, so it must be the file's
# exact byte count, sent whole rather than as a stream.

# The browser says it is done
{:ok, image} = Brando.Uploads.Direct.complete(upload.ref)
```

`presign/4` answers `{:ok, :server}` for a field without a direct CDN; take
the bytes yourself then and store them with `Brando.Uploads.store_upload/4`
(and processing images with `Brando.Uploads.Store.process_upload/3`).

`complete/2` trusts only what `presign/4` recorded: the key, the field and the
declared size and type, which the bucket's own metadata must match. Images
are processed in the background; files and videos are ready at once. An
upload never completed is reaped with its object. Uploads run as `:system`
and have no creator. Who may upload to what is the site's to decide.

Media in a hidden folder is not listed in the image, file or video library,
counted on the alt-text page, or offered by the image picker's browse-all.
It is still public at its URL, like all media.

## Images a connected tool adds

A connected AI tool ([Connected AI tools](mcp.md#add-images)) can add images
to the media library as its person: from a file it has, sent to a one-time
upload URL, from a public `https` address, or from a Figma frame. Each is
stored as an editor's upload is, under the default image config (its types,
size limit and pixel limit, sizes made in the background), in the library
folder the tool names (`uploads` when it names none). An image the library
already has, the same bytes for the same config, is reused instead, and keeps
its focal point and texts. A new one can get its focal point, title and alt
text from the tool, the focal point copied from another image if need be.
The person needs permission to create images. The images are in the library
as soon as the tool adds them, whether or not a proposal using them is
applied.

## Tidy a folder that has filled up

Block media all upload to the default config's folder (`images/site/default`,
`videos/default` and `files/default` unless you changed them), so over the
years each becomes one long list. The image, video and file libraries can sort
it from where the assets are used.

Open the folder under **Resources → Images**, **Videos** or **Files** and
choose **Sort by use**. The Videos and Files libraries' roots are the default
video and file folders, so their loose videos and files are sorted from the
root; that includes those with no folder. The preview lists a folder per entry that uses images,
videos or files from this one, named by type and title (`cases/example-hotel`,
`pages/about`), with a few of them: images as they are, videos by their
thumbnail, files by an icon for their type. Untick the ones to leave, rename
the folders you want different, and move them. The bar above the list offers
**Undo** until you leave the page.

- Only assets directly in the folder are sorted; what is already in a subfolder
  stays, so a later run takes only what has arrived since.
- It sorts the whole folder, so it is not offered while a search narrows the
  list (or while **Not in use** is on). Clear the search to sort.
- An entry and its translations share a folder, named after the entry in the
  default language.
- Assets no entry uses stay where they are. Switch on **Not in use** to see
  them; with it on, the header offers to delete all the list shows, under
  its other filters too. It deletes those it offered that are still unused
  when you confirm, never one added since. It is a soft delete (see below).
  Videos and files go through the same delete as the listing's, so a video
  provider configured to delete on delete loses its copy at once.
- "Not in use" errs towards used: an asset in a table block's rows, in an
  entry in the trash, or in an editor's unsaved recovery copy counts as used,
  though the "Used in" list names only the live entries.
- With group authorization, an entry you may not read shows in the preview
  without its name, type or a folder to rename. Its assets still move, to the
  folder it would get for anyone, and that folder's name is the entry's.
- A move changes the asset's folder, not its files, so no URL changes.
- Undo puts back what is still where the sort put it, and removes the folders
  the sort made once they are empty.
- Sorting needs permission to update the asset type, and **Delete unused** to
  delete it.

An asset several entries use goes to one of them: the entry using the most of
the folder's assets, unless the site ranks its types. Images take their list
from `Brando.Images`; videos and files take their own when they have one, and
the images' list otherwise:

```elixir
config :brando, Brando.Images,
  sweep_priority: [MyApp.Projects.Project, MyApp.Articles.Article, Brando.Pages.Page]

# Optional: shared videos go to articles first, files to projects
config :brando, Brando.Videos, sweep_priority: [MyApp.Articles.Article]
config :brando, Brando.Files, sweep_priority: [MyApp.Projects.Project]
```

From code, `BrandoAdmin.Media.Sweep.plan(:video, folder_id)` returns the
preview, `apply/2` moves and `undo/1` moves back. `plan(:video, :root)` (or
`:file`) plans the library's root: the assets with no folder and those in the
root's own folder. Undo puts those back with no folder.

## What happens to a deleted image's files

Deleting an image or a file is a soft delete: the row is marked and the files
stay, so it can be restored. Thirty days later the nightly purge removes the
row. The files are removed by a separate nightly job,
`Brando.Worker.MediaOrphanCleanup`, which checks image and file rows in
every environment, including the trash and pending uploads. It keeps retired
sizes referenced in stored HTML or a recovery copy. If the scan fails, the
job leaves all files in place. It skips SVGs, dotfiles, symlinks and anything
changed in the last 24 hours. It scans only `images`, `videos`, `files`,
`brando-images` and `brando-private`. With the job disabled, retired sizes
remain on disk.

With [tenancy](tenancy_and_environments.md) the job always runs. A site
without tenancy switches it on:

```elixir
config :brando, media_orphan_cleanup: true
```

It is off by default because such a site can keep files of its own under the
media root that no row knows of, and those would go. See what a run would
remove first:

```elixir
{:ok, report} = Brando.Media.OrphanCleanup.run(nil, dry_run: true)
length(report.deleted)
```

## How media is served

`Brando.Plug.Media` (`plug Brando.Plug.Media, at: "/media"` in the endpoint)
serves uploads from the site's own origin, so a file an editor uploads must
not run as a page of the site. Every media response carries:

- `X-Content-Type-Options: nosniff`: the type is the one the file's extension
  gives, never one the browser guesses from its content;
- `Content-Security-Policy: sandbox`: an SVG or HTML file opened on its own
  becomes a document with an opaque origin and no scripts, which cannot read
  the site's cookies or reach the admin. PDFs do not get it, since browsers
  show no PDF in a sandboxed document; their PDF viewers keep a PDF's scripts
  away from the site.

Images in `<img>`, video and downloads are not affected. A web server or CDN
that serves `/media` itself, without going through the plug, should send the
same headers; `Brando.Plug.Media.media_headers/1` gives them for a path. For
nginx:

```nginx
location /media/ {
  add_header X-Content-Type-Options nosniff always;
  add_header Content-Security-Policy sandbox always;
  location ~* \.pdf$ {
    add_header X-Content-Type-Options nosniff always;
  }
}
```

## Upload lifecycle and delivery checks

The sticky UploadManager owns intake, transfer, validation, progress, and delivery
back to the originating field, block ref, var, or gallery. Uploading an asset does
not save the parent entry. Keep the manager's normal integration when customizing
a field instead of adding a second upload channel inside the form.

An asset can finish transferring before image processing or provider encoding
finishes. Completion callbacks run after the relevant processing/storage milestone
and may retry; make their side effects idempotent. A callback that needs the
parent entry should not assume that the editor has saved its new association yet.

Check a real consumer: upload, wait for readiness, save, reload, inspect the
rendered `src`/`srcset` or download URL, and request the returned asset. Repeat with
an invalid upload, removal, replacement, gallery reordering, and duplication.
Use [CDN delivery](cdn.md) for remote storage and
[content lifecycle](content_lifecycle.md#deletion-and-restoration) for retention.
