# CDN delivery

A CDN configuration connects three separate things: an S3-compatible storage
endpoint, a bucket/object key, and the public URL used by browsers. Configure and
verify all three. Enabling a CDN does not migrate existing media automatically.

Start with working [local media fields](media.md). You need a bucket, credentials
that permit the chosen upload operations, and a public delivery URL. The examples
use DigitalOcean Spaces-style S3 settings; substitute your storage service's
endpoint and region. Keep secrets in runtime environment variables.

## Configure defaults

In the consumer's `config/runtime.exs`:

```elixir
config :brando, Brando.CDN.S3Config, %Brando.CDN.S3Config{
  access_key_id: System.fetch_env!("MEDIA_ACCESS_KEY_ID"),
  secret_access_key: System.fetch_env!("MEDIA_SECRET_ACCESS_KEY"),
  scheme: "https://",
  host: "ams3.digitaloceanspaces.com",
  region: "ams3"
}

media_cdn = %Brando.CDN.Config{
  enabled: true,
  bucket: System.fetch_env!("MEDIA_BUCKET"),
  media_url: "https://media.example.com",
  s3: :default,
  keep_local_copy: true
}

config :brando, Brando.Images, cdn: media_cdn
config :brando, Brando.Files, cdn: media_cdn
```

Use `%Brando.CDN.Config{}` and `%Brando.CDN.S3Config{}` for these shared settings.
The shared image setting also accepts a keyword list. Image delivery and URL
generation use the same defaults. Use the struct for field settings.
`s3: :default` resolves the shared connection above. A missing referenced
default raises a configuration error.

Here `media_url` is the public root **before** `/media`. The renderer's media
prefix supplies that part of the path. Pointing it at a URL that already ends in
`/media` can duplicate the segment.

An image field may supply its own `cdn` config inside its asset `cfg`, including
a different bucket and connection. Server-side image uploads honor it. The
server-side **file** uploader takes its bucket and S3 connection from
`Brando.Files`, even when a field has a CDN config. Keep those settings aligned
for that transport; use verified direct-upload configuration if field-specific
file storage is required. A field's URL setting alone cannot move its bytes.

## Versioned images on DigitalOcean Spaces

Create a Space and [enable its CDN](https://docs.digitalocean.com/products/spaces/how-to/enable-cdn/).
Keep bucket listing private. The application needs access to read, write, set
object ACLs and complete multipart uploads. Direct uploads need deletion of
staging objects. The optional inventory report needs permission to list objects.
Keep the key exclusive to this installation. Use another Space for development.

Use the S3 connection above. For a Space named `mybucket` in Amsterdam the
API host is `ams3.digitaloceanspaces.com`. Set the image delivery URL to
the public CDN endpoint or a dedicated custom domain. Keep uploaded content
on a different origin from the admin, especially for SVG files.

```elixir
config :brando, Brando.Images,
  cdn: %Brando.CDN.Config{
    enabled: true,
    versioned: true,
    bucket: "mybucket",
    media_url: "https://mybucket.ams3.cdn.digitaloceanspaces.com",
    s3: :default,
    public_originals: false,
    keep_local_copy: true
  }
```

Run the `image_processing` and `image_delivery` Oban queues. The default
supervisor allows two concurrent delivery jobs. Workers need access to the
same media directory as the web process. The app must be able to reach both
the API host and the public hostname. Brando uses Req for ExAws unless the
application configured another HTTP client.

When a worker becomes free, editor uploads and crops go ahead of queued
library syncs, repairs and size rebuilds. This applies both when creating
sizes and when uploading them. Verification, restore and local cleanup also
yield to editors. Jobs already running finish normally. A steady stream of
editor uploads can extend a migration, so start large runs during quieter
hours. Sync and repair skip a pending generation while its upload is queued,
running or waiting for a retry.

### Which files are public?

| Object | Access |
| --- | --- |
| `media/brando-sources/<site>/<asset>/private/<sha256>.<ext>` | Private source. The editor requests the original through the authenticated admin route. |
| `media/brando-images/<site>/<generation>/<size>/image.<ext>` | Public size in each generated format. A new crop or resize gets a new URL. |
| `media/brando-images/<site>/<generation>/display.svg` | Public display copy of an SVG. An SVG has the same contents as its source. |
| `brando-staging/<site>/<uuid>.<ext>` | Temporary private destination for a direct PUT. |

The site is `default` without tenancy. Environments of a site can share
published objects. The source key stays stable across resizes of unchanged
bytes. A crop writes a new source and retains the old key. The delivery record
keeps the source history, active keys and any pending generation. Use
`Brando.CDN.image_keys(image)` for the published set.

`img_url(image, :original)` shows the largest available size for a private
source. Set `public_originals: true` to publish the actual source under a
`public` key, including its metadata. When the first local sizes are ready, Brando
queues a refresh for entries already saved with the image. Those pages can
show it even if the CDN is unavailable. Unsaved selections wait for the
editor to save. Publication queues another refresh, which merges with the
first if it is still waiting. A reprocess keeps the last published sizes
until every file in the new generation is uploaded and the worker checks
the public URLs. It sends an unauthenticated `HEAD` to each URL at
`media_url`. Public images must return HTTP 200 with an `image/*` content
type. A private source must return 403 or 404. A redirect, timeout or failed
check leaves the active generation in place while Oban retries. If a private
source is publicly reachable, correct its permissions and purge any cached
copy. Brando sends immutable cache headers
for public images. Configure the [edge cache lifetime](https://docs.digitalocean.com/products/spaces/how-to/manage-cdn-cache/)
separately. A change in visibility does not revoke existing public URLs or
purge cached files.

New versioned sources live under `brando-private/` locally. Brando's media
plug denies direct requests there. Static builds exclude that directory
from the public media tree. **Deny `/media/brando-private/` at any
web server serving the media folder directly** before enabling this option.
Existing flat uploads keep their old paths and access permissions. A backfill
does not make previously public originals private.

For `direct: true` [configure CORS](https://docs.digitalocean.com/products/spaces/how-to/configure-cors/)
for the exact admin origins, PUT and the signed content type. Brando fetches,
validates and copies the staged bytes to a new path and removes the staged
object. Reusing the browser URL cannot replace the delivered source.
Expire abandoned `brando-staging/` objects with a bucket lifecycle rule.
Keep the rest of the bucket outside that rule.

### Rollout and recovery

1. Apply `brando_256_add_image_delivery` and `brando_257_add_render_states`.
   Leave local copies enabled. Open
   **Utilities** and check the image CDN configuration. Upload a gallery and
   inspect the published page, its responsive sources and social image.
   Image-driven refreshes merge by entry and environment, with five seconds
   of quiet and a thirty-second deadline. Saving the entry makes its render
   immediately eligible. A size run holds its pages until delivery finishes.
2. As a superuser, use **Utilities → Image CDN → Sync images** to process
   images without an active generation. The walk queues each image
   independently in batches of 50. Running it again skips delivered images.
   A missing local original of an already delivered image can be recovered
   from its configured bucket. For a migration to a different bucket, first
   restore the local originals with the old credentials.
3. **Verify CDN** downloads and hashes each active original, checks its
   public visibility and checks each size at the bucket and public edge.
   This generates storage and network traffic. **Retry failed images**
   rebuilds failed or interrupted deliveries after the underlying problem
   is fixed. A source absent from both disk and storage requires a backup.
4. **Restore local copies** downloads each source and its sizes into private
   staging. Brando checks the image again before installing the files and
   marking that generation as restored. Wait for restore to finish before
   disabling delivery. Keep the CDN available until stored pages have been re-rendered
   and caches have expired. Maintain an independent backup of the database
   and originals. With `keep_local_copy: false` a new publication queues
   local cleanup after 24 hours. It checks the generation, shared paths,
   remote delivery and [dependent renders](#local-file-cleanup). Restored
   copies, shared paths and legacy source paths are retained.
5. In the site's release console, `Brando.Images.DeliveryInventory.report()`
   compares the two managed media prefixes with all environment schemas,
   including the trash and pending generations. Pass a field config to
   inspect its bucket. The result lists missing and unreferenced keys.
   The report never deletes anything. Archives, recovery copies and cached
   HTML may still reference old generations.

For a live integration check, use a **disposable** CDN-enabled Space. Set
`BRANDO_SPACES_TEST_REGION`, `BRANDO_SPACES_TEST_BUCKET`,
`BRANDO_SPACES_TEST_KEY` and `BRANDO_SPACES_TEST_SECRET` in the environment.
Run `BRANDO_SPACES_LIVE_TEST=1 mix test test/brando/cdn/spaces_integration_test.exs`.
The test uploads a fixture, checks the public bytes and private restore, and
removes its own keys. Ordinary test runs use a simulated bucket.

### Local file cleanup

Keep `keep_local_copy: true` (the default) during rollout. With local cleanup
enabled, Brando marks each affected entry at publication, including pages
embedding a fragment. Only a successful render can clear its marker.
Cancelling a job or pruning its history leaves the marker in place. Entries
first saved with the image after publication need no marker.

Cleanup checks for outstanding jobs, pending markers, rejected renders and
local URLs in stored HTML and recovery copies. If any of these remain, the
worker keeps the files and checks again daily for up to a week after
publication. After that it leaves the files in place.
Use [Render recovery](block_editor.md#render-recovery) to resolve rejected
renders. Keep local copies if templates outside the tracked associations
or long-lived caches still use local paths.

## Flat object paths

For a classic installation with `media_path: "/srv/my_app/media"`, an image
stored as `images/products/cover.jpg` has these locations:

| Meaning | Example |
| --- | --- |
| Database-relative image path | `images/products/cover.jpg` |
| Local original | `/srv/my_app/media/images/products/cover.jpg` |
| S3 object key | `media/images/products/cover.jpg` |
| Public CDN URL | `https://media.example.com/media/images/products/cover.jpg` |

Each processed size has its own stored relative path and object. Files combine
their configured `upload_path` and stored `filename` in the same way. An absolute
filesystem path is never a browser URL, and the S3 service endpoint is not
necessarily your public CDN hostname.

Use the rendering helpers with `prefix: Brando.Utils.media_url()`:

```elixir
Brando.Utils.img_url(image, "large", prefix: Brando.Utils.media_url())
Brando.Utils.file_url(file, prefix: Brando.Utils.media_url())
```

They select a CDN prefix when the record is marked as delivered to the CDN and
its configuration enables it. `Brando.Utils.media_url(file)` is a separate helper:
its global CDN fallback constructs the storage endpoint/bucket URL; use
`file_url/2` when the configured public CDN hostname is required.

In `:multi` tenancy, local media uses `media/{site_key}` while records retain
relative paths. Environments of one site share those bytes. **The site key is
not automatically inserted into the S3 object key.** If
sites share a bucket, configure distinct upload namespaces or buckets and test
for collisions; do not infer remote isolation from local directory isolation.
Job tenant context ensures the correct records/configuration are used, but is
not itself an object-key prefix. See [Sites and environments](tenancy_and_environments.md).

## Flat server-side and direct uploads

Images are uploaded to the application, processed with Image/Vix, and then queued
for delivery of the original and each generated rendition in each of its formats,
in one job per image.
Run the `image_processing` and `default` queues. An image is marked as
delivered once its original and every rendition are in the bucket and their
public URLs pass the same `HEAD` checks as public versioned images. Until
then the app serves local files. Oban retries a failed delivery. Flat paths
are reused, so an upload may already have overwritten an existing object.

With `keep_local_copy: false`, also run the `image_delivery` queue for
[deferred cleanup](#local-file-cleanup) of images used by stored entries.
An unshared image with no dependent renders can be removed locally after
delivery. Recreating sizes fetches a missing original from the bucket. Where
local copies are kept, a missing original is not fetched, and its processing
fails. Recreate sizes only where the CDN config is the site's own: a machine
with a copy of production's config and `keep_local_copy: false` fetches
production's originals and uploads new sizes over production's. Changing
`keep_local_copy` requires a deliberate retention plan; it does not create a
local copy of a direct upload.

Files, images and S3 videos can opt into browser-to-bucket upload with
`%Brando.CDN.Config{enabled: true, direct: true, ...}`. The manager obtains a
presigned destination, transfers bytes, and finalizes the pending intent before
creating/attaching the asset. The bucket must permit the browser's origin,
method, and signed request headers through CORS. The URL signs the declared size,
so the store refuses a body of any other size; browsers set `Content-Length`
themselves, so it needs no CORS entry. Until the URL expires, after ten minutes,
its holder can still replace the object with one of the same size and type. Leave
`direct_acl: nil` unless your bucket requires an ACL header. A direct image's
original is fetched back once it lands, checked against that size and for its
real type, stored like a server upload and processed into its sizes, which
are delivered to the bucket as usual; set `keep_local_copy: false` to have
the local copies removed afterwards. Direct S3 video stores an original
rather than transcoding it.
Use [Videos](videos.md) for Mux, Bunny Stream, and Cloudflare Stream instead.

A successful browser transfer is not enough: failed finalization must not be
reported as an attached asset. Preserve the UploadManager's retry/error display.
Abandoned pending uploads are handled by the upload-intent reaper; already
referenced media has a different retention lifecycle.

## Verify delivery

Upload one new image and one new PDF through the consumer admin. Wait for
processing and delivery, save the parent entry, and reload it. Inspect the
rendered URLs and request the actual objects:

```bash
curl -I https://media.example.com/media/files/products/brochures/example.pdf
curl -I https://media.example.com/media/images/products/covers/example.jpg
```

Replace these paths with those returned by your helpers; generated filenames and
rendition directories are not fixed. Check status, content type, file size, and
`Content-Disposition` for the PDF. Request every image URL advertised in `srcset`.
A working original with missing renditions still produces a broken responsive
image.

A `403` points to credentials, policy, ACL, or signing configuration; a `404` can
mean a wrong public prefix/key or an unfinished delivery job. Inspect the failed
job without logging credentials. Existing local-only records remain local until
uploaded. `Brando.CDN.queue_upload(asset, current_user)` is available for a
controlled backfill after processing/configuration have been verified; track
completion before removing any local bytes.

Replacing a file at the same key may require CDN invalidation. Updating
`content_disposition` affects new uploads; the
`mix brando.files.update_content_disposition` task supports a dry run before
rewriting existing object headers. Run `mix help` for its exact target/options.

Frontend build artifacts use the `Brando.Static` configuration and the deployment workflow, not
image/file field settings. See [Deployment](deployment.md) and the asset-set
section of [Sites and environments](tenancy_and_environments.md) for that lifecycle.
