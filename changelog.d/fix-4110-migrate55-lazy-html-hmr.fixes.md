- `mix brando.migrate55` makes `lazy_html` a runtime dependency, as `mix brando.install` and `mix brando.upgrade` do, so a 0.55 development build upgraded through it boots.

- `mix brando.migrate55` and `mix brando.upgrade` add `config :my_app, hmr: false` to `config/config.exs` when it sets no `hmr` (and `hmr: true` to `config/dev.exs` when that sets none), so the site loads its built assets under `:test`, `:e2e` and `:staging`, not the Vite dev server's.
