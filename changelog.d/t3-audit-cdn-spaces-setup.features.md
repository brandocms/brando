- Images can use private originals and immutable public sizes on Spaces, with sync, verification, repair and restore in Utilities. Apply `brando_256_add_image_delivery` and follow the [image CDN rollout](guides/cdn.md#versioned-images-on-digitalocean-spaces) to opt in.

- Image changes now share one pending render per entry for five quiet seconds, up to thirty seconds from the first change, and an explicit save runs immediately.

- Background renders keep the existing HTML when a module is missing or a populated field would become empty, and superusers can retry failures or restore the previous HTML in Utilities. Apply `brando_257_add_render_states` in every application.

- Image delivery checks each public CDN URL before activation and keeps local files while dependent renders are unconfirmed or their stored or previous HTML uses them. Allow direct `HEAD` requests to the image CDN and run the `image_delivery` queue when using `keep_local_copy: false`.

- Editor uploads and crops go ahead of queued library work during resizing and CDN delivery, and sync and repair skip uploads already in progress.
