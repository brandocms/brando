- `mix brando.gen.backend --upgrade` no longer drops the admin's `pnpm` settings: it moves each one `pnpm-workspace.yaml` has a place for there, into a file of the site's own too, and names the rest.

- The upgrade's notice of legacy EuropaCSS at-rules no longer reports one that only appears in a CSS comment.
