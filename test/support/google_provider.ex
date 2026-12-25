defmodule Brando.Test.GoogleProvider do
  @moduledoc """
  The token and signing key endpoints for Google sign-in tests. Only the
  HTTP calls are stubbed. Assent exchanges the code and verifies a locally
  signed ID token just as it does in the application.
  """

  import ExUnit.Assertions, only: [assert: 1]

  alias Req.Test, as: ReqTest

  @client_id "local-test-client"
  @secret "local-test-secret"

  def config do
    [
      client_id: @client_id,
      client_secret: @secret,
      domains: ["another.example", "Workspace.Test"],
      req_options: [plug: {ReqTest, __MODULE__}]
    ]
  end

  def keys do
    key = :public_key.generate_key({:rsa, 2048, 65_537})
    pem = :public_key.pem_encode([:public_key.pem_entry_encode(:RSAPrivateKey, key)])
    jwk = %{"kid" => "test", "kty" => "RSA", "n" => encode(elem(key, 2)), "e" => encode(elem(key, 3))}
    %{private: pem, public: jwk}
  end

  defp encode(n), do: n |> :binary.encode_unsigned() |> Base.url_encode64(padding: false)

  def stub(keys, request, email, changes \\ %{}) do
    now = System.system_time(:second)

    claims =
      %{
        "iss" => "https://accounts.google.com",
        "sub" => "test-account",
        "aud" => @client_id,
        "iat" => now,
        "exp" => now + 300,
        "nonce" => request["nonce"],
        "email" => email,
        "email_verified" => true,
        "hd" => "workspace.test"
      }
      |> Map.merge(changes)
      |> Map.reject(fn {_, value} -> value == :missing end)

    {:ok, token} = Assent.Strategy.sign_jwt(claims, "RS256", keys.private, private_key_id: "test")

    ReqTest.stub(__MODULE__, fn
      %{host: "oauth2.googleapis.com", request_path: "/token", method: "POST"} = conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        params = URI.decode_query(body)
        assert params["client_id"] == @client_id
        assert params["client_secret"] == @secret
        assert params["redirect_uri"] == request["redirect_uri"]
        assert params["grant_type"] == "authorization_code"
        assert params["code"] == "test-code"
        verifier = Map.fetch!(params, "code_verifier")
        assert byte_size(verifier) in 43..128
        challenge = Base.url_encode64(:crypto.hash(:sha256, verifier), padding: false)

        if challenge == request["code_challenge"] do
          ReqTest.json(conn, %{token_type: "Bearer", access_token: "local", id_token: token})
        else
          conn |> Plug.Conn.put_status(400) |> ReqTest.json(%{error: "invalid_grant"})
        end

      %{host: "www.googleapis.com", request_path: "/oauth2/v3/certs", method: "GET"} = conn ->
        ReqTest.json(conn, %{keys: [keys.public]})
    end)
  end
end
