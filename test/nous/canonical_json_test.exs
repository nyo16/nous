defmodule Nous.CanonicalJSONTest do
  use ExUnit.Case, async: true

  alias Nous.CanonicalJSON

  doctest CanonicalJSON

  defmodule SampleStruct do
    defstruct [:name, :count]
  end

  describe "encode/1" do
    test "encodes unescaped, escaped, control, and multibyte UTF-8 strings accurately" do
      assert CanonicalJSON.encode("") == ~s("")
      assert CanonicalJSON.encode("plain ascii 123") == ~s("plain ascii 123")
      assert CanonicalJSON.encode("a\nb") == ~s("a\\nb")
      assert CanonicalJSON.encode("\n\t\"\\\b\f\r") == ~s("\\n\\t\\"\\\\\\b\\f\\r")
      assert CanonicalJSON.encode(<<0, 1, 0x1F>>) == ~s("\\u0000\\u0001\\u001f")
      assert CanonicalJSON.encode("café \"ok\" 🚀\nend") == ~s("café \\"ok\\" 🚀\\nend")
    end

    test "sorts map keys lexicographically even for maps with > 32 entries" do
      map =
        Map.new(1..40, fn i -> {"k#{String.pad_leading(Integer.to_string(i), 2, "0")}", i} end)

      encoded = CanonicalJSON.encode(map)

      keys =
        Regex.scan(~r/"(k\d\d)":/, encoded)
        |> Enum.map(fn [_, k] -> k end)

      assert keys == Enum.sort(keys)
      assert length(keys) == 40
    end

    test "normalizes integral floats and preserves non-integral floats" do
      assert CanonicalJSON.encode(0.0) == "0"
      assert CanonicalJSON.encode(42.0) == "42"
      assert CanonicalJSON.encode(0.25) == "0.25"
      assert CanonicalJSON.encode(true) == "true"
      assert CanonicalJSON.encode(false) == "false"
      assert CanonicalJSON.encode(nil) == "null"
      assert CanonicalJSON.encode(:superset) == ~s("superset")
    end

    test "raises ArgumentError on colliding atom/string keys and raw structs" do
      assert_raise ArgumentError, ~r/has the key "a" twice/, fn ->
        CanonicalJSON.encode(%{:a => 1, "a" => 2})
      end

      assert_raise ArgumentError, ~r/no encoding for structs/, fn ->
        CanonicalJSON.encode(%SampleStruct{name: "x", count: 1})
      end
    end
  end

  describe "plain/1" do
    test "converts primitives, atoms, dates, structs, maps, tuples, lists, and opaque terms" do
      dt = ~U[2026-12-10 12:34:56Z]
      ndt = ~N[2026-12-10 12:34:56]
      d = ~D[2026-12-10]
      ref = make_ref()
      improper = [1 | 2]

      assert CanonicalJSON.plain(nil) == nil
      assert CanonicalJSON.plain(true) == true
      assert CanonicalJSON.plain(3.5) == 3.5
      assert CanonicalJSON.plain("text") == "text"
      assert CanonicalJSON.plain(:ready) == "ready"
      assert CanonicalJSON.plain(dt) == "2026-12-10T12:34:56Z"
      assert CanonicalJSON.plain(ndt) == "2026-12-10T12:34:56"
      assert CanonicalJSON.plain(d) == "2026-12-10"

      assert CanonicalJSON.plain(%SampleStruct{name: "s", count: 2}) == %{
               "name" => "s",
               "count" => 2
             }

      assert CanonicalJSON.plain({:ok, 1}) == ["ok", 1]
      assert CanonicalJSON.plain([:a, 2]) == ["a", 2]
      assert CanonicalJSON.plain(improper) == inspect(improper)
      assert CanonicalJSON.plain(ref) == inspect(ref)

      assert CanonicalJSON.plain(%{1 => :v, :atom => "a", "str" => {1, 2}}) == %{
               "1" => "v",
               "atom" => "a",
               "str" => [1, 2]
             }
    end
  end

  describe "hash/1 and digest/1" do
    test "returns deterministic sha256 digests invariant to map key insertion order" do
      h1 = CanonicalJSON.hash(%{b: 2, a: 1.0})
      h2 = CanonicalJSON.hash(%{"a" => 1, "b" => 2})

      assert h1 == h2
      assert h1 =~ ~r/\Asha256:[0-9a-f]{64}\z/
      assert h1 == CanonicalJSON.digest(CanonicalJSON.encode(%{a: 1, b: 2}))
      assert CanonicalJSON.digest(["hello", " ", "world"]) == CanonicalJSON.digest("hello world")
    end
  end
end
