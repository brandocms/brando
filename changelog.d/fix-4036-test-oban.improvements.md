- `mix brando.install` gives a new site's tests an Oban of their own in `config/test.exs`, and `mix brando.doctor` warns when a site's tests run Brando's default Oban outside the SQL sandbox.
  Add to `config/test.exs`: `config :brando, Oban, repo: MyApp.Repo, queues: false, plugins: false, testing: :inline`.
