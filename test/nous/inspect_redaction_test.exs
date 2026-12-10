defmodule Nous.InspectRedactionTest do
  use ExUnit.Case, async: true

  alias Nous.{Agent.Context, DecisionModel, RunContext}

  defmodule DummyBackend do
    @behaviour Nous.DecisionModel.Backend

    @impl true
    def decide(_dm, _state, _questions, _opts), do: {:error, :not_implemented}
  end

  defmodule SecretConfigStruct do
    defstruct [:host, :api_key, :password]
  end

  describe "Inspect for Nous.RunContext" do
    test "redacts credentials at top level and nested inside deps while preserving safe fields" do
      secrets = [
        "sk-top-secret-111",
        "tok-nested-222",
        "pw-secret-333",
        "hdr-secret-444",
        "struct-key-555",
        "struct-pw-666",
        "kw-secret-777",
        "dm-secret-888"
      ]

      dm =
        DecisionModel.new(DummyBackend,
          model: "clef-flash",
          base_url: "https://decisions.example.com",
          api_key: "dm-secret-888",
          timeout: 5_000
        )

      ctx =
        RunContext.new(%{
          database: MyApp.Repo,
          max_tokens: 4096,
          token_count: 12,
          api_key: "sk-top-secret-111",
          nested: %{
            access_token: "tok-nested-222",
            password: "pw-secret-333",
            headers: [{"authorization", "Bearer hdr-secret-444"}],
            label: "safe-label"
          },
          config_struct: %SecretConfigStruct{
            host: "db.internal",
            api_key: "struct-key-555",
            password: "struct-pw-666"
          },
          kw_opts: [base_url: "https://api.example.com", client_secret: "kw-secret-777"],
          decision_model: dm
        })

      output = inspect(ctx)

      for secret <- secrets do
        refute output =~ secret, "expected #{inspect(secret)} to be redacted from #{output}"
      end

      assert output =~ "[REDACTED]"
      assert output =~ "MyApp.Repo"
      assert output =~ "max_tokens: 4096"
      assert output =~ "token_count: 12"
      assert output =~ "safe-label"
      assert output =~ "db.internal"
    end

    test "redacts sensitive principal fields while preserving tenant_id and user_id" do
      ctx =
        RunContext.new(%{},
          principal: %{
            tenant_id: "tenant-acme",
            user_id: "user-42",
            jwt: "eyJhbGciOiJIUzI1NiJ9.secret",
            access_token: "principal-tok-999",
            email: "alice@example.com",
            session_id: "sess-secret-123"
          }
        )

      output = inspect(ctx)

      assert output =~ "tenant-acme"
      assert output =~ "user-42"
      refute output =~ "eyJhbGciOiJIUzI1NiJ9.secret"
      refute output =~ "principal-tok-999"
      refute output =~ "alice@example.com"
      refute output =~ "sess-secret-123"
      assert output =~ "[REDACTED]"
    end

    test "handles nil principal and non-map deps cleanly" do
      assert inspect(RunContext.new(:plain_dep)) =~ ":plain_dep"
    end
  end

  describe "Inspect for Nous.DecisionModel" do
    test "redacts credentials in opts while keeping non-secret options visible" do
      dm =
        DecisionModel.new(DummyBackend,
          model: "clef-flash",
          base_url: "https://decisions.example.com",
          api_key: "sk-dm-key-abc",
          api_token: "cf-tok-def",
          auth: {:bearer, "bearer-ghi"},
          headers: [{"x-api-key", "hdr-jkl"}],
          max_state_tokens: 8192,
          timeout: 3_000
        )

      output = inspect(dm)

      refute output =~ "sk-dm-key-abc"
      refute output =~ "cf-tok-def"
      refute output =~ "bearer-ghi"
      refute output =~ "hdr-jkl"
      assert output =~ "[REDACTED]"
      assert output =~ "clef-flash"
      assert output =~ "https://decisions.example.com"
      assert output =~ "max_state_tokens: 8192"
      assert output =~ "timeout: 3000"
    end

    test "redacts URI userinfo/query, Req.Request, and Ecto.Changeset without crashing" do
      uri =
        URI.parse("https://alice:uri-pass-111@api.example.com/v1?api_key=uri-key-222&model=gpt-4")

      req =
        Req.new(
          url: "https://bob:req-pass-333@api.example.com/v1?access_token=req-qtok-444&ok=1",
          headers: [
            {"x-api-key", "req-xkey-555"},
            {"cookie", "sid=req-cookie-666"},
            {"proxy-authorization", "Basic req-proxy-777"},
            {"helicone-auth", "Bearer req-heli-888"}
          ],
          body: %{password: "req-body-pw-999", note: "safe-body"},
          auth: {:bearer, "req-opt-tok-000"},
          receive_timeout: 5_000
        )
        |> Req.Request.put_private(:client_secret, "req-priv-aaa")
        |> Req.Request.put_private(:tag, "safe-priv")

      changeset =
        Ecto.Changeset.cast(
          {%{}, %{username: :string, password: :string, api_token: :string}},
          %{
            "username" => "safe-user",
            "password" => "cs-pw-bbb",
            "api_token" => "cs-tok-ccc"
          },
          [:username, :password, :api_token]
        )

      secrets = [
        "alice",
        "uri-pass-111",
        "uri-key-222",
        "bob",
        "req-pass-333",
        "req-qtok-444",
        "req-xkey-555",
        "req-cookie-666",
        "req-proxy-777",
        "req-heli-888",
        "req-body-pw-999",
        "req-opt-tok-000",
        "req-priv-aaa",
        "cs-pw-bbb",
        "cs-tok-ccc"
      ]

      payload = %{uri: uri, req: req, changeset: changeset}

      for target <- [
            RunContext.new(payload),
            DecisionModel.new(DummyBackend,
              model: "clef-flash",
              uri: uri,
              req: req,
              changeset: changeset
            ),
            Context.new(deps: payload)
          ] do
        output = inspect(target, limit: :infinity, printable_limit: :infinity)

        for secret <- secrets do
          refute output =~ secret, "expected #{inspect(secret)} to be redacted from #{output}"
        end

        assert output =~ "[REDACTED]"
        assert output =~ "model=gpt-4"
        assert output =~ "safe-body"
        assert output =~ "safe-priv"
        assert output =~ "safe-user"
      end
    end
  end
end
