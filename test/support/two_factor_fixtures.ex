defmodule Brando.TwoFactorFixtures do
  @moduledoc "Two-factor authentication turned on, as a user does it."

  import Ecto.Query, only: [from: 2]

  alias Brando.Users.Security
  alias Brando.Users.TwoFactor

  @doc """
  Turns two-factor authentication on for `user` with a new secret and the
  app's current code: `{secret, recovery_codes}`. The code that turned it on
  is used up; the current step is cleared, so a test can use it again.
  """
  def enable(user) do
    secret = TwoFactor.new_secret()
    {:ok, codes} = TwoFactor.enable(user, secret, TwoFactor.current_code(secret), proof: "admin")
    Brando.Repo.repo().update_all(from(s in Security, where: s.user_id == ^user.id), set: [totp_last_step: nil])
    {secret, codes}
  end
end
