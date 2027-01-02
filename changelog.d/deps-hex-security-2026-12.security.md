- Phoenix is 1.8.18 and LiveView 1.2.18, with the security fixes in [Phoenix](https://github.com/phoenixframework/phoenix/blob/v1.8.18/CHANGELOG.md) and [LiveView](https://github.com/phoenixframework/phoenix_live_view/blob/v1.2.18/CHANGELOG.md).
  Run `mix deps.update phoenix phoenix_live_view`. If your application pins
  their JavaScript packages, update them to `1.8.18` and `1.2.18` respectively
  and rebuild your backend assets.

- The lock includes security fixes for TLS verification, HTTP and CSV parsing, decimal parsing and email delivery.
  Run `mix deps.update mint hpax plug nimble_csv decimal swoosh` in your application.
