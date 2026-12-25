# Videos

Brando supports video fields with multiple upload strategies for different hosting providers.

<!-- usage-rules:start topic="media" -->

### Video Fields in Blueprints

Define a video field in your schema's assets:

```elixir
assets do
  asset :video, :video,
    cfg: %{
      upload_strategy: :mux,
      allowed_mimetypes: ["video/mp4", "video/webm", "video/quicktime"],
      size_limit: 500_000_000,
      meta: %{
        mux: %{
          "max_resolution_tier" => "1080p",
          "playback_policies" => ["public"]
        }
      }
    }
end
```

A field's `cfg` applies to the videos added through it: their upload strategy,
upload path and limits. The video picker opens on the videos added for the
field, and its "Whole library" tab lists every other video, in the library's
own folders. A video picked from there is used as it is, not copied: it is a
record of the provider's video, and its config was only used when it was
added. Uploads and "Add from URL" in either tab still use the field's `cfg`.

The picker's search box narrows the videos in the folder on screen by title,
source URL, provider id or the uploaded file's name. A provider's own library
has a separate search in its panel (below). In Resources → Videos, the "Title
or source" filter matches the same fields.

The header of Resources → Videos adds videos the way the picker does:
**Upload**, **Add from URL**, and **Add from …** for each provider library
(below). Each puts the video into the folder in view, and at the root into
the default video folder. They use the default video config, so the URL and
provider buttons follow its `allow_external_urls`, and all of them need
permission to create videos.

### Add webhook to your endpoint

Webhook plugs must come BEFORE `Plug.Parsers` to read raw body for signature verification. They read at most 1 MiB of it and answer 413 for a larger body.

A webhook names the provider's video, not a site. With tenancy, the plug
updates the video in every environment holding it, of every active site (in
single-site mode, of the configured site), and tells the editors following it
there. A soft-deleted copy stays as it is. When one environment's update
fails, the others are still updated and the plug answers with an error.

#### Mux

```elixir
plug BrandoWeb.Plugs.MuxWebhook,
  mount: ["api", "videos", "mux", "webhook"]

# Your existing `plug Plug.Parsers, ...` follows here
```

#### Bunny Stream

```elixir
plug BrandoWeb.Plugs.BunnyWebhook,
  mount: ["api", "videos", "bunny", "webhook"]

# Your existing `plug Plug.Parsers, ...` follows here
```

#### Cloudflare Stream

```elixir
plug BrandoWeb.Plugs.CloudflareStreamWebhook,
  mount: ["api", "videos", "cloudflare", "webhook"]

# Your existing `plug Plug.Parsers, ...` follows here
```

#### Vimeo

Vimeo has no webhooks, so there is no plug to mount. `Brando.Worker.VimeoStatus`
polls each upload until it is ready; it runs on the `:default` Oban queue.

### Upload Strategies

The `upload_strategy` determines where videos are uploaded:

| Strategy      | Description |
|---------------|-------------|
| `:none`       | No uploads: pick from the library or add by URL (the default when nothing is configured) |
| `:local`      | Server upload, files stored on server/CDN |
| `:s3`         | Direct original-file upload to S3-compatible storage; no transcoding |
| `:mux`        | Direct upload to Mux for streaming |
| `:bunny`      | Direct upload to Bunny Stream with TUS resumable uploads |
| `:cloudflare` | Direct resumable upload to Cloudflare Stream |
| `:vimeo`      | Direct resumable upload to Vimeo (plan with video file access) |

Only implemented strategies are accepted during Blueprint compilation. S3 stores
the original video and creates a normal `:upload` Video; use Mux, Bunny,
Cloudflare or Vimeo when adaptive streaming/transcoding is required.

### Global Default Strategy

Uploads are opt-in. Choose where videos go for the whole site:

```elixir
# config/config.exs
config :brando, :default_video_upload_strategy, :mux
```

When not configured, it is `:none`: editors can pick a video from the library
or add one by URL, but nothing offers an upload. Set `:local` to upload to the
server.

This setting affects:
- Video fields whose `cfg` doesn't set `upload_strategy`
- Video blocks in the Villain editor
- Any video picker without a specific config target
- The **Upload** button in **Resources → Videos**, which uploads into the
  folder in view and shows only to editors who may create videos

A field that sets its own `upload_strategy` keeps it. A provider strategy
without credentials offers no upload either, the same as `:none`.

### Provider Requirements

A provider strategy only offers the "Upload file" button when
`Brando.Videos.upload_available?/1` is true for it:

| Strategy      | Required keys |
|---------------|---------------|
| `:mux`        | `access_token_id`, `access_token_secret`, `webhook_secret` |
| `:bunny`      | `api_key`, `library_id`, `cdn_hostname`, `webhook_secret` |
| `:cloudflare` | `account_id`, `api_token`, `webhook_secret` |
| `:vimeo`      | `access_token` |

<!-- usage-rules:end -->

The webhook secret is required because an upload without it starts and never
completes. Vimeo is the exception: it has no webhooks, and its uploads are
polled instead. Bunny signs its webhooks with the library Read-Only API key, so it
accepts `read_only_api_key` as an alias for `webhook_secret` — both the upload
check and `BrandoWeb.Plugs.BunnyWebhook` fall back to it.

#### Boot-time configuration check

`Brando.Supervisor` runs `Brando.Videos.ProviderConfigCheck` at startup, so a
misconfigured deploy shows up in the boot log instead of on the first editor's
file pick. It reports only:

- **Partial credentials** — some of a provider's credential keys are set and
  others are missing or empty.
- **Credentials without a webhook secret** — uploads would never complete and
  the upload control would not render (`webhook_secret`, or
  `read_only_api_key` for Bunny).
- **An unusable default strategy** — `default_video_upload_strategy` names a
  provider that has no usable credentials.

A provider with no configuration at all is not reported; that is simply a
provider the site does not use.

Problems are logged as errors and boot continues, in production too, since
refusing to start would turn a misconfiguration into an outage and break dev,
test and CI environments that legitimately have no credentials. The same
problems, in the same words, are listed under Video providers in the System
check on **Configuration → Utilities** and by `mix brando.doctor`, as a
warning, so an admin sees them without reading the boot log.

To fail the boot instead, on any of the three problems:

```elixir
config :brando, :strict_video_provider_config, true
```

Whether that is safe depends on how the release is deployed. With Florist's
blue/green layout, a release that fails to boot never passes the health check:
the deploy is aborted and the old colour keeps serving, so strict mode stops a
misconfigured release. With the `:single` layout (what `mix brando.migrate55`
generates), the deploy restarts the service on the new release first, and a
release that refuses to boot takes the site down until it is fixed or rolled
back.

<!-- usage-rules:start topic="media" -->

### Mux Configuration

For Mux uploads, you need to configure your credentials:

```elixir
# config/config.exs
config :brando, Brando.Videos.Uploaders.Mux,
  access_token_id: System.get_env("MUX_TOKEN_ID"),
  access_token_secret: System.get_env("MUX_TOKEN_SECRET"),
  webhook_secret: System.get_env("MUX_WEBHOOK_SECRET")
```

<!-- usage-rules:end -->

#### Mux Provider Settings

Available settings via `meta.mux`:

| Setting | Description | Values |
|---------|-------------|--------|
| `max_resolution_tier` | Maximum transcoding resolution | `"1080p"` (Brando default), `"1440p"`, `"2160p"` |
| `video_quality` | Encoding quality level | `"basic"`, `"plus"`, `"premium"` |
| `playback_policies` | Who can view the video | `["public"]` |
| `static_renditions` | MP4 renditions, replacing `mux_static_renditions` below | `[%{"resolution" => "720p"}]` |

`max_resolution_tier` accepts only the three values above — Mux rejects anything
else (`"720p"`, `"480p"`) with `Invalid max resolution tier value`. Set it to
`nil` to drop it from the request entirely and let Mux pick based on the source.

`video_quality` (formerly `encoding_tier`, where `basic` was `baseline` and
`plus` was `smart`) has no Brando default. When unset, Mux applies the
organization default — `basic` for newer accounts, `plus` for older ones — so
set it explicitly if encoding cost matters. `basic` uses a reduced encoding
ladder at a lower target quality; `plus` and `premium` use per-title encoding.

Brando merges `meta.mux` into Mux's `new_asset_settings` verbatim, so any other
setting the Mux asset API accepts can be passed here as well. Only
`playback_policies` is validated up front; other invalid values surface as a Mux
API error when the upload is initiated, not at compile time.

Signed Mux playback is rejected until the application provides a token-signing
boundary. Legacy `playback_policy` and `mp4_support` settings are translated to
the current Mux request fields (`mp4_support: "standard"` asks for the
configured static renditions below), but new configuration should use the
fields above.

#### Mux static renditions

New Mux assets ask for MP4 static renditions at 720p and 1080p, which a video
can play instead of the stream (see [Playback quality](#playback-quality)).
The list is set in config:

```elixir
# config/config.exs
config :brando, Brando.Videos, mux_static_renditions: [720, 1080]
```

Mux makes 270, 360, 480, 540, 720, 1080, 1440 and 2160, and skips any that
would need upscaling, so a 2160 rendition also needs a source and a
`max_resolution_tier` that high. `[]` asks for none. Each rendition has its
own storage and delivery cost on Mux.

Mux makes a rendition after the asset is ready, and reports it through the
`video.asset.static_rendition.*` webhooks, which `BrandoWeb.Plugs.MuxWebhook`
records in `meta.mux.static_renditions`, in each environment that holds the
asset. A video offers only the renditions Mux reports ready, and streams
until then. The webhooks store the renditions only: a video's size, aspect
ratio and duration stay as the editor left them. The `highest` rendition
older uploads asked for is not used.

Assets made before keep streaming until they have renditions. A task asks
Mux for the configured renditions, but only for the videos that would play
an MP4, to save Mux storage. A video plays one when an entry shows it (in a
block, a ref, a variable, a field or a gallery) as an autoplaying video
without controls or a play button under Automatic quality, or when it has a
fixed MP4 quality, on the video or on a placement. Only what Brando stores
counts: a video that autoplays because a template passes `autoplay: true`
needs autoplay set on the video or its placement to be picked up. Videos that
only stream are listed as skipped.

Mux won't make a resolution beside the `highest` rendition, or any static
rendition while an asset's legacy `mp4_support` is on. On such an asset the
task first deletes `highest` (Brando never plays it) or sets `mp4_support` to
`none`. Without `--apply` it changes nothing and lists each video with what it
would do:

```bash
mix brando.videos.mux_renditions
mix brando.videos.mux_renditions --apply
```

If Mux refuses a step, the task asks for nothing more on that asset and says
so. If it refuses a resolution after `highest` was deleted, the asset has no
MP4 until the task runs again, and the list says that too.

From a release, `Brando.Videos.Uploaders.Mux.add_static_renditions/1` does the
same, and logs each video's result. See what it would do first:

```bash
bin/my_app rpc "Brando.Videos.Uploaders.Mux.add_static_renditions(dry_run: true) |> IO.inspect()"
bin/my_app rpc "Brando.Videos.Uploaders.Mux.add_static_renditions() |> IO.inspect()"
```

Running it again stores what Mux has made by then, which a site without the
webhook needs, asks for nothing twice, and picks up videos that have become
loops since.

### Bunny Stream Configuration

For Bunny Stream uploads, configure your credentials:

```elixir
# config/runtime.exs
config :brando, Brando.Videos.Uploaders.Bunny,
  api_key: System.get_env("BUNNY_API_KEY"),
  webhook_secret: System.get_env("BUNNY_READ_ONLY_API_KEY"),
  library_id: System.get_env("BUNNY_LIBRARY_ID"),
  cdn_hostname: System.get_env("BUNNY_CDN_HOSTNAME")
```

#### Environment Variables

| Variable | Description |
|----------|-------------|
| `BUNNY_API_KEY` | Your Bunny Stream Library API key |
| `BUNNY_READ_ONLY_API_KEY` | Read-Only API key used to verify Bunny webhook signatures |
| `BUNNY_LIBRARY_ID` | Your Video Library ID (numeric) |
| `BUNNY_CDN_HOSTNAME` | CDN hostname for HLS playback (e.g., `vz-abc123.b-cdn.net`) |

#### Upload endpoint

The admin's browser sends the file to Bunny's tus endpoint,
`https://video.bunnycdn.com/tusupload`. Set `tus_endpoint` to send it
elsewhere, such as a test double. A path is resolved against the admin page:

```elixir
config :brando, Brando.Videos.Uploaders.Bunny,
  tus_endpoint: "/e2e/bunny/tus"
```

#### Webhook Setup

Configure the webhook URL in your Bunny Stream dashboard:

```
https://yoursite.com/api/videos/bunny/webhook
```

Bunny will send status updates when videos finish encoding. The webhook plug
rejects requests unless the `v1` HMAC signature validates against
`webhook_secret` (the library Read-Only API key).

> #### Bunny deliveries can be replayed {: .warning}
>
> Unlike Mux and Cloudflare, **Bunny's signature covers the raw body only — it
> carries no timestamp**, so Brando has nothing to check freshness against and
> the other two plugs' 5-minute tolerance has no equivalent here. Anyone who
> captures a valid Bunny delivery can resubmit it indefinitely and it will
> verify.
>
> Bunny's Stream webhook documentation says of the `v1` scheme: *"The URL,
> timestamp, HTTP method, and headers are not part of the v1 signature."*
> `v1` is the only version
> [their docs](https://bunny.net/docs/stream/webhooks) define.
>
> The exposure is bounded: a replayed webhook re-applies a status Bunny already
> sent for a video the site already owns, so the realistic effect is a video
> being moved back to an earlier encoding status. It cannot introduce a video,
> retarget one, or carry an attacker's payload, because the body is signed.
>
> Terminate TLS in front of the endpoint so deliveries are not capturable in
> transit, and treat the Read-Only API key as the secret it is.

#### Bunny Blueprint Example

```elixir
assets do
  asset :video, :video,
    cfg: %{
      upload_strategy: :bunny,
      allowed_mimetypes: ["video/mp4", "video/webm", "video/quicktime"],
      size_limit: 500_000_000
    }
end
```

#### Playback quality

A Bunny or Mux video plays streamed over HLS, or as a progressive MP4 at one
resolution. An MP4 reaches its first frame sooner, which suits a short
autoplaying loop; the stream adapts to the viewer's connection, which suits a
video someone watches through. Bunny makes the MP4s (`play_360p.mp4` up to
`play_1080p.mp4`, never above the source) when the library's **MP4 Fallback**
encoding setting is on, for uploads made after it was turned on. Mux makes the
static renditions Brando asks for, from 270p up to 2160p (see
[Mux static renditions](#mux-static-renditions)).

The choice is a video's **Quality**:

| Quality | Plays |
|---------|-------|
| `:auto` (Automatic) | The stream when the video shows controls or a play button, otherwise the MP4 at the site default |
| `:hls` (Streaming) | The stream |
| `:mp4_270` to `:mp4_2160` | That MP4, else the next resolution down, else the lowest |

A video without MP4s plays the stream whatever its quality. The editor offers
the qualities the video has.

Editors set it in the video's settings (the video drawer of a video field, or
the video library), and override it for one placement in a video block or ref
and in a gallery's settings for the video; an empty value inherits. A template
gives the default for its placement, which an editor's choice overrides:

```heex
<.video video={@project.listing_video} opts={[quality: :mp4_720]} />
```

```liquid
{% video entry.listing_video { quality: "mp4_720" } %}
```

The site default is what Automatic plays as an MP4:

```elixir
# config/config.exs
config :brando, Brando.Videos, default_mp4_resolution: 720
```

Brando learns whether a video has MP4s from Bunny when it finishes encoding
or is added from the Bunny library, and keeps it in `meta.bunny`; a Mux
video's renditions are in `meta.mux`. A video
stored before Brando kept it streams until **Fetch thumbnails and titles**
in the video library, or **Fetch details** for the selected videos, looks it
up. `Brando.Videos.Playback` resolves the source for both
templates and blocks. Saving a video, or looking it up, renders the entries
whose blocks show it again, so their stored HTML follows.

The wrapper (`[data-smart-video]`) of a Bunny or Mux video says what the
server chose and what else there is, for a site script that picks another MP4
for the size the video ends up at:

| Attribute | Holds | Absent |
|-----------|-------|--------|
| `data-quality` | The quality the video resolved to, after the editor's choice and the template's: `auto`, `hls` or `mp4_720` and the like | Never, on a Bunny or Mux video |
| `data-mp4-resolutions` | The MP4 resolutions the video has, lowest first: `360,480,720,1080` | When the video has no MP4s |
| `data-mp4-src-template` | The MP4 URL with `{resolution}` where the number goes: `https://vz-abc123.b-cdn.net/{video_guid}/play_{resolution}p.mp4`, `https://stream.mux.com/{playback_id}/{resolution}p.mp4` | When the video has no MP4s |

Replace `{resolution}` with one of `data-mp4-resolutions` to get that MP4's
URL; any other number may not exist. Upgrade only a video whose
`data-quality` is `auto`: any other value is a choice an editor or the
template made, and the source in `data-src` already follows it. Other video
types carry none of the three. Stored block HTML carries them once it is
rendered again, as above or with `mix brando.entries.resave`.

#### Posters

A thumbnail you choose in Brando for a Bunny or Mux video stays in use
until you replace or remove it. The library, live preview, published pages
and video metadata use that image. A cover chosen on a video block applies
only to that block. Removing it reveals the video's shared thumbnail.
An explicit `poster` URL takes precedence on the video element and in the
block's JSON-LD metadata. A URL like `//cdn.example/cover.jpg` takes the
site's scheme in JSON-LD. A separate cover picture over the player still
shows the image chosen for the block.

Without a Brando thumbnail, a public Mux video shows its provider frame.
Bunny names its frame in `meta.bunny.thumbnail_url` (`thumbnail.jpg` until
a custom thumbnail is set). The editor shows a placeholder if Bunny's
`cdn_hostname` is missing or blank. A thumbnail changed in Bunny's dashboard after
encoding sends no webhook. Select the videos in the video library and choose
**Fetch details** under the selection's actions to pick up its new name.
(The header's
**Fetch thumbnails and titles** button looks up only videos that lack
something, which a ready Bunny video does not.) To do that for every ready
Bunny video at once, in every environment with tenancy, run on the server:

```sh
bin/my_app rpc "Brando.Release.refresh_bunny_videos()"
```

It asks Bunny once for each video, writes only the ones that changed, and
prints how many it refreshed, how many were unchanged and which failed. Run it
again for those.

Changing a video refreshes stored HTML for entries that show it directly,
in galleries or through globals, including HEEx modules that call
`Brando.Sites.global/3` or `Brando.Sites.get_global/3` directly. Processing a
cover or moving it to a CDN also refreshes the pages that use it, even if
the video is in the trash.

Brando clears cached testimonial queries before rendering pages that select
a testimonial with a video field, or use a list datasource declared on the
testimonial schema. This includes shared modules and their active site
overrides. If a custom list datasource returns entries from a different
schema, Brando cannot infer that dependency. Rebuild the affected pages
when those videos change. For lists of many videos, preload the thumbnails
together (`preload: [clip: :thumbnail]`) to avoid a query per cover.

To rebuild previously stored HTML for every entry, run
`mix brando.entries.resave` or, on a server,
`bin/my_app rpc "Brando.Content.Resave.run()"`. The 0.55 upgrade includes
this step in [Repair derived data](migrating_from_053.md#4-repair-derived-data).

#### Playback URLs

Bunny videos stream over HLS, as below, unless their quality picks an MP4:

```elixir
# Get playback URL for a video
{:ok, url} = Brando.Videos.Uploaders.Bunny.get_playback_url(video)
# => "https://vz-abc123.b-cdn.net/{video_guid}/playlist.m3u8"

# Get embed iframe URL
{:ok, url} = Brando.Videos.Uploaders.Bunny.get_embed_url(video)
# => "https://iframe.mediadelivery.net/embed/{library_id}/{video_guid}"
```

### Cloudflare Stream Configuration

```elixir
# config/runtime.exs
config :brando, Brando.Videos.Uploaders.Cloudflare,
  account_id: System.get_env("CLOUDFLARE_ACCOUNT_ID"),
  api_token: System.get_env("CLOUDFLARE_STREAM_API_TOKEN"),
  webhook_secret: System.get_env("CLOUDFLARE_STREAM_WEBHOOK_SECRET"),
  delete_remote_on: :on_purge
```

The API token needs Stream write access. Register the public webhook URL once
for the Cloudflare account; Cloudflare returns the signing secret used above.
The plug verifies `Webhook-Signature` against the exact raw body and rejects
stale timestamps. Cloudflare permits one Stream webhook subscription per
account.

```elixir
asset :video, :video,
  cfg: %{
    upload_strategy: :cloudflare,
    size_limit: 2_000_000_000,
    meta: %{cloudflare: %{"max_duration_seconds" => 3_600}}
  }
```

Cloudflare signed playback is rejected until the application has a
token-signing boundary. Brando stores the HLS/DASH and thumbnail URLs from the
signed processing webhook.

### Vimeo Configuration

```elixir
# config/runtime.exs
config :brando, Brando.Videos.Uploaders.Vimeo,
  access_token: System.get_env("VIMEO_ACCESS_TOKEN"),
  # Optional: the folder new uploads go into
  folder_uri: System.get_env("VIMEO_FOLDER_URI"),
  delete_remote_on: :on_purge
```

Vimeo needs a plan with access to video files — Standard, Advanced, Pro,
Business, Premium or Enterprise — and a personal access token (generated at
developer.vimeo.com) with the `public`, `private`, `upload`, `edit`, `delete`
and `video_files` scopes.

Uploads go straight from the browser to Vimeo with tus; the token never leaves
the server. Vimeo has no webhooks, so `Brando.Worker.VimeoStatus` polls each
upload until Vimeo reports it available: every 15 seconds at first, backing off
to every 15 minutes, and giving up after 24 hours.

A ready video is stored as type `:vimeo_account` and renders through Brando's
`<video>` component from the adaptive HLS link in Vimeo's `files` field. Those
links do not expire (unlike the `play` links, which last 24 hours), so cached
pages and static builds keep working. They carry the token's id: revoking the
token stops them playing. Without the `video_files` scope there are no file
links, and the video falls back to Vimeo's embedded player.

```elixir
asset :video, :video,
  cfg: %{
    upload_strategy: :vimeo,
    size_limit: 5_000_000_000,
    meta: %{vimeo: %{"privacy_view" => "unlisted", "folder_uri" => "/users/1/projects/2"}}
  }
```

`privacy_view` is `"unlisted"` by default, and may be `"anybody"`, `"nobody"` or
`"disable"`. `"nobody"` keeps the video off vimeo.com entirely and still plays
through the HLS link. Password privacy is rejected — Brando has nowhere to keep
the password.

`:vimeo_account` is separate from `:vimeo`, which is a pasted link to any
Vimeo video. A pasted link is never deleted remotely; a `:vimeo_account` video
follows `delete_remote_on`.

### S3-compatible Original Video Storage

`:s3` requires an explicit direct CDN config on the video config. `media_url`
must be the public origin for the bucket; bucket CORS must allow `PUT` from the
admin origin and allow the signed `Content-Type` header (plus `x-amz-acl` only
when `direct_acl` is configured).

```elixir
asset :video, :video,
  cfg: %{
    upload_strategy: :s3,
    upload_path: "videos/projects",
    size_limit: 2_000_000_000,
    cdn: %Brando.CDN.Config{
      enabled: true,
      direct: true,
      bucket: System.fetch_env!("VIDEO_BUCKET"),
      media_url: System.fetch_env!("VIDEO_MEDIA_URL"),
      s3: :default
    }
  }
```

The server signs the exact content type and the declared size, so the store
refuses a body of any other size. After the browser PUT completes, it HEADs the
server-owned key and verifies `Content-Length` and `Content-Type` before creating
the CDN-backed File and ready Video rows. Modern AWS buckets
should use bucket policies/Object Ownership and leave `direct_acl` unset; set it
only for compatible services that explicitly require an object ACL.

### Adding Videos Already in a Provider

The video picker can add a video that is already in a provider's library —
uploaded in the provider's own dashboard, or by Brando earlier. Every
configured provider gets an "Add from …" button next to "Add from URL"; it
lists the account's videos newest first, with search where the provider's API
has it (Bunny, Cloudflare and Vimeo; Mux has none).

Bunny Stream's collections and Vimeo's folders can be browsed one at a time:
a dropdown next to the search, on "All videos" to start with, lists them with
the number of videos each holds, up to the first 1,000 (the dropdown says when
there are more). The search runs within the one chosen. Vimeo cannot search
inside a folder, so a search there goes through the account's search and keeps
the folder's own videos, not those of its subfolders. Listing them all, each
video shows the name of the collection or folder it is in. Mux and Cloudflare
Stream have no such grouping, so their library is one list.

With several sites (`tenancy_mode: :multi`), a site shows the button only when
an installation superuser has put it in a provider library group, and then
lists the videos the sites of its group hold and those no site holds. Videos
other sites upload are not listed otherwise. The collection dropdown leaves out
the counts there, as they take in every site's videos. See
[Video provider libraries](tenancy_and_environments.md#video-provider-libraries).

- A video that is still processing or has failed is listed but cannot be added.
- Mux and Cloudflare videos that need signed playback cannot be added: Brando
  has no token signer.
- A video that already has a record in Brando is marked "In library", and
  adding it selects that record rather than creating a second one.
  In Resources → Videos it is only marked, and stays in its folder.
- Adding a video whose record was deleted and waits for its purge restores
  that record, for an editor who may restore videos, rather than creating a
  second one. A record deleted with `delete_remote_on: :on_delete` is not
  restored: its video may be gone at the provider, so it is added as a new
  record if the provider still has it.
- The button follows `allow_external_urls`, and needs permission to create
  videos.

An added video is marked `meta["imported"] = true`. Deleting it in Brando
removes the record only — `delete_remote_on` never applies to it, since the
video may be in use outside Brando. With several sites, a video uploaded
through Brando is not deleted at the provider either while another site
holds it.

The same operations are available in code through
`Brando.Videos.ProviderLibrary`:

```elixir
Brando.Videos.ProviderLibrary.providers()
# => [%{strategy: :vimeo, label: "Vimeo", search?: true, collections?: true}]

{:ok, %{items: items, next: cursor}} = Brando.Videos.ProviderLibrary.list(:vimeo, query: "harbour")

{:ok, [%{id: "12345", name: "Client A", count: 6}]} = Brando.Videos.ProviderLibrary.collections(:vimeo)
{:ok, %{items: items, next: cursor}} = Brando.Videos.ProviderLibrary.list(:vimeo, collection: "12345")
{:ok, video} = Brando.Videos.ProviderLibrary.import(:vimeo, "76979871", user, config_target: "default")
```

A provider joins by implementing the optional `list_remote/1`,
`import_remote/3`, `library_meta_path/0` and `library_searchable?/0`
callbacks of `Brando.Videos.Uploader`. One that groups its videos also
implements `list_collections/1`, takes `:collection` in `list_remote/1`, and
gives each item its `:collection_id`. `list_collections/1` returns
`{:ok, collections, :truncated}` when it stops reading before the end, and
`list_remote/1` returns `{:error, :collection_not_found}` for a collection the
provider can tell it no longer has.

### Remote Video Deletion

When videos are deleted from the Brando admin, you can optionally delete the source video from the provider (Mux/Bunny/Cloudflare/Vimeo). Configure this per-uploader:

#### Configuration

```elixir
# config/runtime.exs
config :brando, Brando.Videos.Uploaders.Mux,
  # ... existing config ...
  delete_remote_on: :on_purge

config :brando, Brando.Videos.Uploaders.Bunny,
  # ... existing config ...
  delete_remote_on: :on_purge

config :brando, Brando.Videos.Uploaders.Cloudflare,
  # ... existing config ...
  delete_remote_on: :on_purge

config :brando, Brando.Videos.Uploaders.Vimeo,
  # ... existing config ...
  delete_remote_on: :on_purge
```

#### Options

| Value | Description |
|-------|-------------|
| `:on_delete` | Delete from provider immediately when soft-deleted in admin |
| `:on_purge` | Delete from provider when soft-delete expires after 30 days (default) |
| `false` | Never delete from provider |

Videos added from a provider's library are never deleted remotely, whatever
this is set to. Nor is a video while another record of the same environment
still plays it, such as one added again from the provider's library after
the deleted record; the deleted record is purged all the same. With named
environments, a video is not deleted remotely
while another current environment of the site, such as the production that
staging was copied from, still has a record of it (with `:on_delete`, a
deleted record does not count); the deleting environment's record is deleted
all the same. See
[Videos in several environments of a site](tenancy_and_environments.md#videos-in-several-environments-of-a-site).

#### Behavior

- **`:on_delete`**: When a user deletes a video in the admin, it's removed from its provider as soon as the delete is saved; a delete that is rolled back leaves it there. The video cannot be restored from the provider. If the provider could not answer (a timeout, a connection error, a 5xx or a 429 response), a background job (`Brando.Worker.VideoRemoteDelete`) asks it again, up to 20 times over about twelve days. If the provider refuses the delete in any other way, or is still unavailable after the last try, the video stays at the provider, and a warning in the log names the video.
- **`:on_purge`** (default): Videos are soft-deleted locally first. After 30 days, when the soft-delete purger runs, the video is permanently deleted from both the database and the provider. This allows video restoration during the grace period. If the provider could not answer (a timeout, a connection error, a 5xx or a 429 response), the record is kept, a warning in the log names it, and the next purge asks the provider again. When the provider could not be reached, timed out, or took 3 seconds or more to answer with an error (such as a gateway's 504), that purge does not ask it about its other videos either, in any environment: they are kept for the next purge too. A provider that answered with an error status at once is still asked about each of its other videos. The purger has 30 seconds for each run, and a provider's delete gives up after 5 seconds to connect and 10 for the answer to come, which counts as a provider that could not be reached (see [Delete timeouts](#delete-timeouts)). If several providers hang in the same run, the purger can still run out of time; it is then stopped, and the records it did not get to wait for the next run. If the provider refuses the delete in any other way, such as a revoked token, the record is purged all the same and the video stays at the provider.
- **`false`**: Videos are only deleted locally. Provider videos remain and must be manually cleaned up.

A deleted video is not restored from the trash while the library of its
environment has a live record of the same provider video, such as one added
again from the provider's library: the trash says which record that is, and
the deleted one comes back once that record is deleted. One record per
provider video keeps the provider's webhooks finding the right one.

#### Delete timeouts

A delete at the provider, whether the purge's, an `:on_delete` delete or its
retry, waits 5 seconds to connect and 10 seconds for the answer to come. An
answer that trickles in is cut off within twice that. Through a proxy, the
connect has three steps, each with its own 5 seconds: the connect to the
proxy, the proxy's answer to the tunnel request, and the TLS handshake
through the tunnel. The provider's other
calls keep Req's timeouts. A provider that answers more slowly loses the
call, and its video is deleted on the next try, which finds it gone if the
provider finished the first delete after all. Set them per provider, in
milliseconds:

```elixir
config :brando, Brando.Videos.Uploaders.Mux,
  # ... existing config ...
  delete_connect_timeout: 5_000,
  delete_receive_timeout: 10_000
```

They win over the same timeouts in the provider's `req_options` and in
Req's `default_options`, also when they are set inside `finch` or
`connect_options`, and in a proxy's options there. With a `finch` pool, the
pool's own connection options set the connect timeout. Finch's default is 5
seconds, so a pool started with a longer connect timeout makes the delete
wait that long.

### Uploading in a Video Field, Block or Variable

A video field, a video block and a video variable offer Upload, and take a file
dropped on them, whenever their strategy can upload. `:local` and a configured
`:s3` go through the upload manager. A provider strategy (`:mux`, `:bunny`,
`:cloudflare`, `:vimeo`) with its credentials sends the file from the browser
straight to the provider, as the video picker does, with the field's, block's
or variable's own config target. It takes the video once the file is with the
provider, and the provider's webhook reports when it has been encoded. Without
the credentials it cannot upload, and says so when a file is dropped on it.

If another video is chosen, or the video removed, while the file is still on
its way, that choice stands, and the uploaded video stays in the library.

An upload in the video picker goes to the field, block, variable or row the
picker was open for when the file was chosen, even if the picker has since been
opened for another, and on the same terms: if that one shows another video by
the time the file is stored, the upload stays in the library. If the provider
refuses to finish the upload, the editor is told and the video stays in the
library. A provider upload still on its way stops if the picker is opened for
a field that doesn't upload to a provider.

A video variable takes a provider upload in an entry's form, and in a global
set's own edit form. A variable on the Globals screen (`/admin/globals`) and a
module's default value choose from the library instead. A variable in a block's
settings, shown only while the block's configure dialog is open, uploads
through the video picker, so that closing the dialog doesn't stop the upload.
So does a variable in a block's table row, since rows can be inserted and moved
while a file is on its way.

### Video Blocks

Video blocks in the Villain editor use the global `default_video_upload_strategy` setting, unless their config target names another. The block and the video picker show Upload when that strategy can take an upload: `:local` and a configured `:s3` upload through the upload manager, and a provider strategy uploads directly to the provider once it has credentials and a webhook secret (Bunny also needs `library_id` and `cdn_hostname`). Without them Upload is hidden, since an upload would never finish processing.

The upload flow:
1. The user drops a video file on the block, or picks one with Upload in the block or the video picker
2. The file is uploaded directly to the provider (e.g., Mux)
3. The video record is created and associated with the block
4. Provider webhooks update the video status when processing completes

Until the provider reports the video ready, a video field, block ref or video
variable shows "Processing video…" in place of its thumbnail, in every editor
with the entry open. The webhook's report replaces it with the thumbnail and
the video's details, without a reload, and an open live preview reloads to
show the player. The report is not an edit: the entry is not marked changed.
A video the provider failed to process shows "Video processing failed".

### Playback settings

`autoplay`, `preload`, `loop`, `muted`, `controls` and `aspect_ratio` are columns
on `Brando.Videos.Video`, not part of the asset `cfg` — the `cfg` is upload
configuration only. They resolve in three layers, and the first one with an
answer wins:

1. **A render-time override** — a video block's own settings, or arguments to the
   `{% video entry.video { loop: false } %}` tag.
2. **The video record** — what the editor set in the video drawer or the Edit
   video form, where each setting is Default, On or Off. Default stores
   nothing, for the next layer.
3. **A built-in default** in `Brando.HTML.Video`.

Passing `false` counts as answering. `{% video entry.video { autoplay: false } %}`
turns autoplay off on a record that has it on, and a block that sets `loop: false`
beats a record with `loop: true`. Only `nil` means "I have no opinion, ask the
next layer".

The answers show on the `<video>` and on its `[data-smart-video]` wrapper,
which carries `data-autoplay`, `data-controls`, `data-loop` and `data-muted`
for each setting that is on. A script that replaces the `<video>` with its own
player can read them from the wrapper, and so does the live preview, to tell
whether a setting changed.

#### Lazy loading

A video rendered as `<video>` is lazy unless something says otherwise: its
source goes in `data-src` on the `[data-smart-video]` wrapper and on the
`<video>`, which has no `src`, and the wrapper carries `data-preload`. The
browser downloads nothing until the site's video script sets the source, so a
page with many videos does not start them all while it loads. A visitor
without JavaScript gets the `<noscript>` video inside the wrapper, which has
its `src`, and `controls` and `autoplay` when the video has them. A video
that is not lazy has no `<noscript>` video: its own `<video>` has the source.

In a project made with `mix brando.install` that script is Jupiter's
`SmartVideo`, started in `assets/frontend/js/index.js`. It sets a lazy video's
source as the wrapper comes within 300 px of the viewport, and gives every
wrapper `data-revealed` as it loads: the installed CSS hides
`[data-smart-video]` until then. It plays an autoplay video only while the
video is in view. A click on the play button plays or pauses the video, and so
does a click on a video without controls. A Bunny or Mux video served as HLS
plays natively where the browser can; elsewhere `SmartVideo` loads `hls.js`
for it, so a page without such a video loads none of it. The installed CSS
places the cover and the play button on the video and its caption below it,
lets a click through the cover to the video, keeps the play button above the
cover, and hides both while the video plays. A video with controls shows no
cover, which would hide the controls.

`lazy: false` puts the source in the `<video>`'s `src`, so the browser starts
loading it as it parses the page, before any script runs. Use it for a video
that must start before the page's JavaScript, or on a site whose script
expects `src` on the `<video>`:

```heex
<.video video={@project.cover_video} opts={[autoplay: true, lazy: false]} />
```

```liquid
{% video entry.video { lazy: false } %}
```

The `lazy` option's older name, `preload`, still works: `preload: true` is
lazy and `preload: false` eager. When a call passes both, `lazy` wins. YouTube
and Vimeo embeds, and a Vimeo account video without a file link, render an
iframe, so `lazy` does not apply to them.

The editor's setting is **Lazy load**, stored in the record's `preload`
column, and a video block's or gallery object's Lazy load overrides it. In the
module editor, a video ref sets Lazy load and Autoplay for the blocks made from
the module, and a media ref's video template sets Lazy load, Autoplay, Loop,
Muted and Controls: Default leaves the setting to the video, On and Off set it.
A gallery block's settings dialog for one of its videos sets the same five for
that placement, in the same way.

The built-in defaults:

| Setting | Default |
|---|---|
| `autoplay` | `false` |
| `muted` | `false` — but the rendered attribute is `autoplay or muted`, since browsers block unmuted autoplay |
| `controls` | `false` |
| `loop` | **`true`** |
| `lazy` (the `preload` column) | **`true`** |
| `aspect_ratio` | the provider's, where it has one |

#### Field-level defaults

The video record's playback columns carry no default of their own, so a freshly
uploaded video answers "no opinion" to everything and falls through to the table
above. To start new videos on a particular setting, declare it on the **form**
field:

```elixir
forms do
  form do
    tab gettext("Content") do
      fieldset do
        input :video, :video,
          label: t("Video"),
          defaults: %{loop: true, muted: true}
      end
    end
  end
end
```

These are merged onto the blank video before the drawer opens, so the drawer's
switches show them and saving persists them. They apply to **new** videos only —
an existing record keeps whatever it has.

Because they set the record, they sit at layer 2: a block or `{% video %}`
override still wins over them, and they in turn beat the built-in defaults. Keys
must be real `Brando.Videos.Video` fields; anything else raises.

To change what a video *block* passes to the player — layer 1 — override
`video_file_options/1` in your parser; see the
[Villain parser](villain_parser.md) guide.

### Videos in Galleries

Gallery fields (`asset :my_gallery, :gallery`) hold both images and videos. Videos
can be added to a gallery in three ways:

1. **Select existing videos** — the "Select videos" button opens the video picker.
2. **Add from URL** — the video picker accepts YouTube, Vimeo and direct video URLs,
   http(s) or without a scheme. The picker's preview embeds a provider video from
   its id, on the provider's own host.
3. **Upload video files**:
   - With `:local` or a configured `:s3` strategy, the gallery's "Upload media"
     button takes video files as well as images, uploads them through the
     upload manager and appends them to the gallery.
   - With a provider strategy (`:mux`/`:bunny`/`:cloudflare`), upload through the video picker's
     "Upload file" button instead — the uploaded video is selected into the
     gallery automatically.

Gallery assets can override image and video upload behavior independently:

```elixir
asset :my_gallery, :gallery,
  cfg: %{
    image: %{upload_path: "images/projects/gallery"},
    video: %{
      upload_path: "videos/projects/gallery",
      upload_strategy: :mux,
      size_limit: 500_000_000
    }
  }
```

A legacy flat gallery `cfg` is treated as the image configuration. Module
gallery refs and gallery vars can further override the image/video config targets
and restrict the allowed media types in their contextual configuration.

### Video Config Options

Full list of `Brando.Type.VideoConfig` options:

| Option | Type | Default | Description |
|--------|------|---------|-------------|
| `upload_strategy` | atom or nil | `nil` | Where to upload videos; `nil` follows `default_video_upload_strategy` |
| `upload_path` | string | `"videos/default"` | Path for local uploads |
| `cdn` | `Brando.CDN.Config` or nil | `nil` | Required enabled/direct config for `:s3` |
| `allowed_mimetypes` | list | `["video/mp4", ...]` | Accepted video formats |
| `size_limit` | integer | `100_000_000` | Max file size in bytes |
| `allow_uploads` | boolean | `true` | Enable file uploads |
| `allow_external_urls` | boolean | `true` | Enable URL-based videos and adding from a provider library |
| `random_filename` | boolean | `false` | Randomize uploaded filenames |
| `slugify_filename` | boolean | `true` | Slugify uploaded filenames |
| `overwrite` | boolean | `false` | Write over an existing file with the same name instead of making the name unique (`:local`/`:s3`) |
| `force_filename` | string or nil | `nil` | Store under this filename; only applied together with `overwrite: true` |
| `completed_callback` | function, MFA or nil | `nil` | Called with the video and user when a local upload is stored or a provider video first becomes ready (see below) |
| `meta` | map | `%{}` | Provider-specific settings |

`completed_callback` takes an arity-2 function or `{module, function,
extra_args}`; the video and user are passed before the extra arguments.
Provider webhooks and processing may retry or deliver twice, so callbacks with
external side effects should be idempotent.
