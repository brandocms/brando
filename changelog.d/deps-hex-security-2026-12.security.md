- Phoenix 1.8.19 limits memory use when decoding socket messages, and LiveView 1.2.18 fixes cross-site scripting in dynamic tags, joins that skipped a `live_session`'s `on_mount` hooks or kept a LiveView running after navigation, and uploads that used up CPU and memory by listing many entries.
  From Phoenix 1.8.19 a verified route or route helper raises when a whole path parameter is `.` or `..`.
  Run `mix deps.update phoenix phoenix_live_view`. If your application pins
  their JavaScript packages, update them to `1.8.19` and `1.2.18` respectively
  and rebuild your backend assets.

- The lock includes security fixes for TLS verification, HTTP and CSV parsing, decimal parsing and email delivery.
  Run `mix deps.update mint hpax nimble_csv decimal swoosh` in your application.

- The lock moves to Plug 1.21.0, which keeps other users of the server from reading uploaded files while a request handles them, and Postgrex 0.23.1, which refuses a server that skips a required channel binding and requires Decimal 3, whose parser rejects numbers with a huge exponent.
  Run `mix deps.update postgrex plug` in your application and check that `mix.lock` has `postgrex` 0.23.1: a dependency that holds `decimal` at 2.x keeps the old one without an error. In the same change edit the endpoint's `Plug.Parsers`:
  replace `{:multipart, length: 100_000_000}` with `{:multipart, file_length: 100_000_000}`.
  From Plug 1.21 a multipart `:length` limits the form fields kept in memory (1 MB by default) and `:file_length` the uploaded files; before 1.21 `:file_length` does nothing and files are held to 8 MB.
  Plug 1.21 also reads at most 1 MB of a JSON body, down from 8 MB: an endpoint that takes larger JSON bodies sets `{:json, length: 8_000_000}`.

- BrandoJS moves to DOMPurify 3.5.2, and it and the install templates to Vite 8.3.8 or later, whose development server no longer runs code sent to it when it is exposed to the network; the generated frontend requires Terser 5.51.4, which no longer writes source code into source maps set to leave it out.
  Run `pnpm add -D vite@^8.3.8` in `assets/backend` and `pnpm add -D vite@^8.3.8 terser@^5.51.4` in `assets/frontend`.
  Then run `mix brando.assets.setup --backend-only` in the application's root to update BrandoJS, and DOMPurify and the LiveView client with it. Add `--npm` when `assets/backend/package.json` takes `@brandocms/brandojs` from npm: without it the task keeps the version pinned there.
  Commit `package.json` and `pnpm-lock.yaml` in both folders.
