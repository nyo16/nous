defmodule Nous.UtilTest do
  use ExUnit.Case, async: true

  alias Nous.Util

  doctest Nous.Util

  describe "safe_existing_atom/2" do
    test "converts a binary to an existing atom" do
      assert Util.safe_existing_atom("ok") == :ok
    end

    test "returns the fallback for unknown atoms" do
      assert Util.safe_existing_atom("definitely_not_an_atom_xyz9") == nil

      assert Util.safe_existing_atom("definitely_not_an_atom_xyz9", "kept") ==
               "kept"
    end

    test "never mints new atoms" do
      binary = "unminted_atom_#{:erlang.unique_integer([:positive])}"
      assert Util.safe_existing_atom(binary, binary) == binary

      assert_raise ArgumentError, fn -> String.to_existing_atom(binary) end
    end

    test "atoms pass through unchanged" do
      assert Util.safe_existing_atom(:already) == :already
      assert Util.safe_existing_atom(nil) == nil
    end

    test "non-binary, non-atom input returns the fallback" do
      assert Util.safe_existing_atom(123) == nil
      assert Util.safe_existing_atom(%{}, :fallback) == :fallback
    end
  end

  describe "split_gen_opts/1" do
    test "splits :name into GenServer opts" do
      assert Util.split_gen_opts(name: MyServer, foo: 1) ==
               {[name: MyServer], [foo: 1]}
    end

    test "returns empty gen opts when :name is absent" do
      assert Util.split_gen_opts(foo: 1) == {[], [foo: 1]}
    end

    test "treats an explicit nil name as absent" do
      assert Util.split_gen_opts(name: nil, foo: 1) == {[], [foo: 1]}
    end
  end

  describe "atomize_keys/1" do
    test "converts keys that are existing atoms" do
      assert Util.atomize_keys(%{"name" => "a", "id" => 1}) == %{name: "a", id: 1}
    end

    test "leaves unknown keys as binaries" do
      binary = "unknown_key_#{:erlang.unique_integer([:positive])}"
      assert Util.atomize_keys(%{binary => 1}) == %{binary => 1}
    end

    test "leaves values untouched and handles mixed keys" do
      assert Util.atomize_keys(%{"name" => %{"nested" => true}, already: :atom}) ==
               %{name: %{"nested" => true}, already: :atom}
    end
  end

  describe "exports?/3" do
    test "returns true for exported functions and false for missing or non-module inputs" do
      assert Util.exports?(Enum, :map, 2)
      refute Util.exports?(Enum, :definitely_not_a_fun, 2)
      refute Util.exports?(NonExistentModuleXYZ, :foo, 0)
      refute Util.exports?("not_a_module", :map, 2)
      refute Util.exports?(Enum, :map, -1)
    end
  end

  describe "truncate_for_log/2" do
    test "leaves short binaries intact, truncates oversized binaries, and inspects non-binaries" do
      assert Util.truncate_for_log("hello", 10) == "hello"
      assert Util.truncate_for_log("abcdefghij", 4) == "abcd... (truncated)"
      assert Util.truncate_for_log(%{a: 1}, 50) == "%{a: 1}"
    end
  end

  describe "sensitive_key?/1, scrub_uri/2, and redact_principal/1" do
    test "matches credential keys and preserves token counters" do
      for k <- [:api_key, "x-api-key", :access_token, "jwt", :headers, :userinfo, "camelPassword"] do
        assert Util.sensitive_key?(k), "expected #{inspect(k)} to be sensitive"
      end

      for k <- [:max_tokens, :token_count, :token_limit, :token_budget, :author, :model, 123] do
        refute Util.sensitive_key?(k), "expected #{inspect(k)} not to be sensitive"
      end
    end

    test "scrub_uri/2 redacts or drops userinfo, authority credentials, and secret query params" do
      uri = URI.parse("https://u:p@host.example/p?api_key=s1&token=s2&ok=1&flag")

      redacted = Util.scrub_uri(uri, :redact)
      assert redacted.userinfo == "[REDACTED]"
      assert redacted.authority == "[REDACTED]@host.example"
      assert redacted.query == "api_key=[REDACTED]&token=[REDACTED]&ok=1&flag"

      dropped = Util.scrub_uri(uri, :drop)
      assert dropped.userinfo == nil
      assert dropped.authority == "host.example"
      assert dropped.query == "ok=1&flag"
    end

    test "redact_principal/1 keeps tenant_id/user_id (atom or string) and masks all else" do
      assert Util.redact_principal(nil) == nil
      assert Util.redact_principal("opaque") == "[REDACTED]"

      assert Util.redact_principal(%{"user_id" => "u1", tenant_id: "t1", email: "a@b.c"}) == %{
               :tenant_id => "t1",
               "user_id" => "u1",
               :email => "[REDACTED]"
             }
    end
  end
end
