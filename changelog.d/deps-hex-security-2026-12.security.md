- Phoenix 1.8.18 limits memory use when decoding socket messages and LiveView 1.2.16 fixes cross-site scripting in dynamic tags.
  Run `mix deps.update phoenix phoenix_live_view`. If your application pins
  their JavaScript packages, update them to `1.8.18` and `1.2.16` respectively
  and rebuild your backend assets.

- The lock includes security fixes for TLS verification, HTTP and CSV parsing, decimal parsing and email delivery.
  Run `mix deps.update mint hpax plug nimble_csv decimal swoosh` in your application.
