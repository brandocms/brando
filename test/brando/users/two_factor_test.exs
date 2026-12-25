defmodule Brando.Users.TwoFactorTest do
  use ExUnit.Case, async: true
  use Brando.ConnCase

  alias Brando.Factory
  alias Brando.TwoFactorFixtures
  alias Brando.Users
  alias Brando.Users.RecoveryCode
  alias Brando.Users.Security
  alias Brando.Users.SecurityEvent
  alias Brando.Users.SecurityPolicy
  alias Brando.Users.TwoFactor
  alias Brando.Users.UserConfig

  defp user(attrs \\ []), do: Factory.insert(:random_user, Keyword.merge([config: %UserConfig{}], attrs))

  defp code_at(secret, step_offset),
    do: NimbleTOTP.verification_code(secret, time: System.os_time(:second) + step_offset * 30)

  defp actions(user) do
    Repo.all(from e in SecurityEvent, where: e.user_id == ^user.id, order_by: [asc: e.id], select: e.action)
  end

  describe "turning it on" do
    test "needs a code the app shows for the new secret, and emails the user" do
      user = user()
      secret = TwoFactor.new_secret()

      assert {:error, :invalid_code} = TwoFactor.enable(user, secret, "000000", proof: "admin")
      refute TwoFactor.enabled?(user)

      assert {:ok, codes} = TwoFactor.enable(user, secret, TwoFactor.current_code(secret), proof: "admin")
      assert TwoFactor.enabled?(user)
      assert length(codes) == 10
      assert Enum.all?(codes, &(&1 =~ ~r/^[a-z2-9]{5}-[a-z2-9]{5}$/))
      assert TwoFactor.recovery_codes_left(user) == 10
      assert :two_factor_enabled in actions(user)

      email = user.email
      assert_received {:email, %{to: [{"", ^email}], subject: "Two-factor authentication was turned on"}}
    end

    test "a session alone is not enough: it needs the password" do
      user = user()
      session = Users.generate_user_session_token(user)
      secret = TwoFactor.new_secret()
      code = TwoFactor.current_code(secret)

      assert {:error, :invalid_proof} = TwoFactor.enable(user, secret, code)
      assert {:error, :invalid_proof} = TwoFactor.enable(user, secret, code, proof: "not the password")
      refute TwoFactor.enabled?(user)
      # Nothing was logged out
      assert Users.get_user_by_session_token(session)
      # The wrong proof counts towards the lockout
      assert [%{details: %{"reason" => "confirm"}} | _] =
               Repo.all(from e in SecurityEvent, where: e.user_id == ^user.id and e.action == :login_failed)

      # The setup screen of a sign-in whose password was right a moment ago
      pending_id = Users.token_id(Users.generate_pending_token(user), "pending_2fa")
      assert {:ok, _codes} = TwoFactor.enable(user, secret, code, proof: {:signed_in_now, pending_id})
    end

    test "a waiting sign-in vouches only while it lasts, for its own user, without a factor yet" do
      user = user()
      other = user()
      pending_id = Users.token_id(Users.generate_pending_token(user), "pending_2fa")
      secret = TwoFactor.new_secret()
      code = TwoFactor.current_code(secret)

      assert {:error, :invalid_proof} = TwoFactor.enable(other, secret, code, proof: {:signed_in_now, pending_id})
      assert {:error, :invalid_proof} = TwoFactor.enable(user, secret, code, proof: {:signed_in_now, nil})

      # The owner resets their password, which ends the
      # attacker's waiting sign-in
      {:ok, _} = Users.reset_user_password(user, %{password: "a new one", password_confirmation: "a new one"})
      assert {:error, :invalid_proof} = TwoFactor.enable(user, secret, code, proof: {:signed_in_now, pending_id})
      refute TwoFactor.enabled?(user)

      # An expired one does not vouch either
      expired_id = Users.token_id(Users.generate_pending_token(user), "pending_2fa")

      Repo.update_all(from(t in Brando.Users.UserToken, where: t.id == ^expired_id),
        set: [inserted_at: NaiveDateTime.add(NaiveDateTime.utc_now(), -11 * 60)]
      )

      assert {:error, :invalid_proof} = TwoFactor.enable(user, secret, code, proof: {:signed_in_now, expired_id})
    end

    test "logs out the other sessions, keeping the current one" do
      user = user()
      current = Users.generate_user_session_token(user)
      other = Users.generate_user_session_token(user)
      secret = TwoFactor.new_secret()

      {:ok, _codes} =
        TwoFactor.enable(user, secret, TwoFactor.current_code(secret), proof: "admin", keep_id: Users.token_id(current))

      assert Users.get_user_by_session_token(current)
      refute Users.get_user_by_session_token(other)
    end

    test "the QR code and key carry the secret" do
      user = user()
      secret = TwoFactor.new_secret()
      uri = TwoFactor.otpauth_uri(user, secret)

      assert uri =~ "otpauth://totp/"
      assert uri =~ "secret=" <> Base.encode32(secret, padding: false)
      assert TwoFactor.qr_code_svg(uri) =~ ~r/\A<svg /
      assert String.replace(TwoFactor.display_secret(secret), " ", "") == Base.encode32(secret, padding: false)
    end
  end

  describe "encryption at rest" do
    test "the stored secret is encrypted for the user, and only decrypts for them" do
      user = user()
      {secret, _codes} = TwoFactorFixtures.enable(user)

      %{rows: [[stored]]} = Repo.query!("SELECT totp_secret FROM users_security WHERE user_id = $1", [user.id])

      refute stored =~ Base.encode32(secret, padding: false)
      refute String.contains?(stored, secret)
      assert {:ok, ^secret} = Brando.Crypto.decrypt(stored, "users.totp_secret:#{user.id}")
      assert :error = Brando.Crypto.decrypt(stored, "users.totp_secret:#{user.id + 1}")
    end

    test "recovery codes are stored as keyed hashes" do
      user = user()
      {_secret, [code | _]} = TwoFactorFixtures.enable(user)

      hashes = Repo.all(from c in RecoveryCode, where: c.user_id == ^user.id, select: c.hashed_code)
      refute Enum.any?(hashes, &String.contains?(&1, String.replace(code, "-", "")))
      refute :crypto.hash(:sha256, String.replace(code, "-", "")) in hashes
    end
  end

  describe "codes" do
    test "accepts the app's code, and one step either side" do
      user = user()
      {secret, _codes} = TwoFactorFixtures.enable(user)

      assert {:ok, :totp} = TwoFactor.verify(user, code_at(secret, -1))
      assert {:ok, :totp} = TwoFactor.verify(user, code_at(secret, 0))
      assert {:ok, :totp} = TwoFactor.verify(user, code_at(secret, 1))
      refute TwoFactor.valid_totp?(user, code_at(secret, 3))
    end

    test "a code works once, and an older one never after it" do
      user = user()
      {secret, _codes} = TwoFactorFixtures.enable(user)
      code = code_at(secret, 0)

      assert {:ok, :totp} = TwoFactor.verify(user, code)
      assert {:error, :invalid} = TwoFactor.verify(user, code)
      assert {:error, :invalid} = TwoFactor.verify(user, code_at(secret, -1))
      assert {:ok, :totp} = TwoFactor.verify(user, code_at(secret, 1))
    end

    test "rejects anything else" do
      user = user()
      TwoFactorFixtures.enable(user)

      assert {:error, :invalid} = TwoFactor.verify(user, "")
      assert {:error, :invalid} = TwoFactor.verify(user, nil)
      assert {:error, :invalid} = TwoFactor.verify(user, "12345")
      assert {:error, :invalid} = TwoFactor.verify(user, "abcde-fghij")
    end

    test "a user without two-factor authentication has no valid codes" do
      user = user()
      refute TwoFactor.valid_totp?(user, "123456")
    end
  end

  describe "recovery codes" do
    test "come from secure random bytes, not :rand" do
      # The same :rand seed twice gives the same Enum.random results; secure
      # random bytes do not repeat
      :rand.seed(:exsss, {1, 2, 3})
      first = for _ <- 1..20, do: TwoFactor.new_recovery_code()
      :rand.seed(:exsss, {1, 2, 3})
      second = for _ <- 1..20, do: TwoFactor.new_recovery_code()

      assert first != second
      assert Enum.all?(first ++ second, &(&1 =~ ~r/^[a-km-np-z2-9]{5}-[a-km-np-z2-9]{5}$/))
      assert length(Enum.uniq(first ++ second)) == 40
    end

    test "every character of the alphabet comes up" do
      chars =
        for _ <- 1..200,
            char <- String.graphemes(String.replace(TwoFactor.new_recovery_code(), "-", "")),
            uniq: true,
            do: char

      assert length(chars) == 32
    end

    test "each works once, written any way" do
      user = user()
      {_secret, [first, second | _]} = TwoFactorFixtures.enable(user)

      assert {:ok, :recovery_code} = TwoFactor.verify(user, first)
      assert {:error, :invalid} = TwoFactor.verify(user, first)
      assert {:ok, :recovery_code} = TwoFactor.verify(user, " " <> String.upcase(String.replace(second, "-", "")))
      assert TwoFactor.recovery_codes_left(user) == 8
    end

    test "one user's code does not work for another" do
      user = user()
      other = user()
      {_secret, [code | _]} = TwoFactorFixtures.enable(user)
      TwoFactorFixtures.enable(other)

      assert {:error, :invalid} = TwoFactor.verify(other, code)
    end

    test "making new ones asks for the password or a code, and replaces the old" do
      user = user()
      {secret, [old | _]} = TwoFactorFixtures.enable(user)

      assert {:error, :invalid_proof} = TwoFactor.regenerate_recovery_codes(user, "wrong")
      assert {:ok, new_codes} = TwoFactor.regenerate_recovery_codes(user, "admin")
      assert {:error, :invalid} = TwoFactor.verify(user, old)
      assert {:ok, :recovery_code} = TwoFactor.verify(user, hd(new_codes))

      assert {:ok, _codes} = TwoFactor.regenerate_recovery_codes(user, TwoFactor.current_code(secret))
      assert :recovery_codes_created in actions(user)
    end
  end

  describe "turning it off" do
    test "asks for the password or a current code" do
      user = user()
      {secret, _codes} = TwoFactorFixtures.enable(user)

      assert {:error, :invalid_proof} = TwoFactor.disable(user, "wrong password")
      assert TwoFactor.enabled?(user)

      assert :ok = TwoFactor.disable(user, TwoFactor.current_code(secret))
      refute TwoFactor.enabled?(user)
      assert TwoFactor.recovery_codes_left(user) == 0
      assert :two_factor_disabled in actions(user)
    end

    test "a recovery code is not enough" do
      user = user()
      {_secret, [code | _]} = TwoFactorFixtures.enable(user)
      assert {:error, :invalid_proof} = TwoFactor.disable(user, code)
    end

    test "not while the sign-in policy requires it" do
      admin = user(role: :superuser)
      user = user(role: :editor)
      TwoFactorFixtures.enable(admin)
      TwoFactorFixtures.enable(user)
      {:ok, _policy} = SecurityPolicy.update(%{"two_factor" => "everyone"}, admin)

      assert {:error, :required} = TwoFactor.disable(user, "admin")
    end
  end

  describe "a secret that no longer decrypts" do
    test "is logged and does not count towards the lockout" do
      user = user()
      {secret, [recovery | _]} = TwoFactorFixtures.enable(user)
      Repo.update_all(from(s in Security, where: s.user_id == ^user.id), set: [totp_secret: "XCP.garbage"])

      log =
        Brando.Test.OwnLog.capture(fn ->
          assert {:error, :unreadable} = TwoFactor.verify(user, TwoFactor.current_code(secret))
          assert {:error, :unreadable} = TwoFactor.confirm(user, TwoFactor.current_code(secret))
        end)

      assert log =~ "cannot be decrypted"
      # Names the command that resets it on the server
      assert log =~ ~s|eval 'Brando.Release.reset_two_factor("<email>")'|
      refute Enum.any?(actions(user), &(&1 == :login_failed))
      # A recovery code still works
      assert {:ok, :recovery_code} = TwoFactor.verify(user, recovery)
    end
  end

  describe "an administrator's reset" do
    test "turns it off, ends the lockout and the sessions, and is logged" do
      admin = user(role: :superuser)
      user = user(role: :editor)
      TwoFactorFixtures.enable(user)
      session = Users.generate_user_session_token(user)
      Repo.insert!(%Security{user_id: user.id, failed_attempts: 0}, on_conflict: :nothing, conflict_target: :user_id)

      Repo.update_all(from(s in Security, where: s.user_id == ^user.id),
        set: [locked_until: DateTime.add(DateTime.utc_now(:second), 600)]
      )

      assert {:ok, _user} = TwoFactor.reset(user.id, admin)
      email = user.email
      assert_received {:email, %{to: [{"", ^email}], subject: "Two-factor authentication was reset"}}
      refute TwoFactor.enabled?(user)
      refute Brando.Users.Throttle.locked_until(user)
      refute Users.get_user_by_session_token(session)

      assert [%{actor_id: actor_id}] =
               Repo.all(from e in SecurityEvent, where: e.user_id == ^user.id and e.action == :two_factor_reset)

      assert actor_id == admin.id
    end

    test "by the system, for whoever runs the server, also for the only administrator" do
      admin = user(role: :superuser)
      TwoFactorFixtures.enable(admin)

      assert {:ok, _user} = TwoFactor.reset(admin.id, :system)
      refute TwoFactor.enabled?(admin)

      assert [%{actor_id: nil}] =
               Repo.all(from e in SecurityEvent, where: e.user_id == ^admin.id and e.action == :two_factor_reset)
    end

    test "is for superusers, and not for your own account" do
      admin = user(role: :superuser)
      editor = user(role: :editor)
      user = user(role: :editor)
      TwoFactorFixtures.enable(user)
      TwoFactorFixtures.enable(admin)

      assert {:error, :forbidden} = TwoFactor.reset(user.id, editor)
      assert {:error, :forbidden} = TwoFactor.reset(admin.id, admin)
      assert TwoFactor.enabled?(user)
    end
  end

  describe "the sign-in policy" do
    test "requires it of everyone, or of the roles it names" do
      admin = user(role: :superuser)
      editor = user(role: :editor)
      TwoFactorFixtures.enable(admin)

      refute TwoFactor.required?(editor)

      {:ok, _} = SecurityPolicy.update(%{"two_factor" => "selected", "two_factor_roles" => ["admin"]}, admin)
      refute TwoFactor.required?(editor)

      {:ok, _} = SecurityPolicy.update(%{"two_factor" => "selected", "two_factor_roles" => ["editor"]}, admin)
      assert TwoFactor.required?(editor)
      assert TwoFactor.must_enroll?(editor)
      assert SecurityPolicy.without_two_factor_count(SecurityPolicy.get()) >= 1

      {:ok, _} = SecurityPolicy.update(%{"two_factor" => "everyone"}, admin)
      assert TwoFactor.required?(admin)
      refute TwoFactor.must_enroll?(admin)
    end

    test "only a superuser saves it, and only once they use two-factor authentication if it applies to them" do
      admin = user(role: :superuser)
      editor = user(role: :editor)

      assert {:error, :forbidden} = SecurityPolicy.update(%{"two_factor" => "everyone"}, editor)
      assert {:error, :enroll_first} = SecurityPolicy.update(%{"two_factor" => "everyone"}, admin)

      assert {:ok, _} =
               SecurityPolicy.update(%{"two_factor" => "selected", "two_factor_roles" => ["editor"]}, admin)

      assert [:policy_changed] = actions(admin)
    end

    test "requiring two-factor authentication keeps Google sessions connected" do
      admin = user(role: :superuser)
      editor = user(role: :editor)
      TwoFactorFixtures.enable(admin)
      google = Users.generate_user_session_token(editor, %{method: :google})
      password = Users.generate_user_session_token(editor)
      Phoenix.PubSub.subscribe(Brando.pubsub(), Users.live_socket_id(google))

      assert {:ok, _} = SecurityPolicy.update(%{"two_factor" => "everyone"}, admin)
      refute Users.token_id(password)
      refute_received %Phoenix.Socket.Broadcast{event: "disconnect"}
      assert Users.get_user_by_session_token(google).id == editor.id
      assert TwoFactor.must_enroll?(editor)
    end

    test "logs out a user who must now set it up, and emails them once" do
      admin = user(role: :superuser)
      editor = user(role: :editor)
      TwoFactorFixtures.enable(admin)
      session = Users.generate_user_session_token(editor)
      assert Users.get_user_by_session_token(session)
      Phoenix.PubSub.subscribe(Brando.pubsub(), Users.live_socket_id(session))

      {:ok, _} = SecurityPolicy.update(%{"two_factor" => "everyone"}, admin)

      # Gone at once, and its open admin views are told to disconnect
      refute Repo.get_by(Brando.Users.UserToken, token: session)
      assert_received %Phoenix.Socket.Broadcast{event: "disconnect"}
      email = editor.email
      assert_received {:email, %{to: [{"", ^email}], subject: "Two-factor authentication is now required"} = notice}
      assert notice.text_body =~ "next time you log in with a password"
      assert notice.html_body =~ "next time you log in with a password"

      # Saving again does not email them again
      {:ok, _} = SecurityPolicy.update(%{"two_factor" => "everyone"}, admin)
      refute_received {:email, %{to: [{"", ^email}]}}
    end
  end

  test "content transfer leaves sign-in security out" do
    user = user()
    other = user()
    TwoFactorFixtures.enable(user)

    tables = user.id |> Users.get_user_content_summary() |> Enum.map(& &1.table)
    refute Enum.any?(tables, &String.starts_with?(&1, "users_"))

    assert {:ok, _} = Users.transfer_user_content(user.id, other.id)
    refute TwoFactor.enabled?(other)
    assert Repo.all(from e in SecurityEvent, where: e.user_id == ^other.id) == []
  end
end
