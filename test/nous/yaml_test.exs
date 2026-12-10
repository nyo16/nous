defmodule Nous.YAMLTest do
  use ExUnit.Case, async: true

  alias Nous.CanonicalJSON
  alias Nous.YAML

  @alias_bomb """
  a: &a
    - lol
    - lol
    - lol
    - lol
    - lol
    - lol
    - lol
    - lol
    - lol
  b: &b
    - *a
    - *a
    - *a
    - *a
    - *a
    - *a
    - *a
    - *a
    - *a
  c: &c
    - *b
    - *b
    - *b
    - *b
    - *b
    - *b
    - *b
    - *b
    - *b
  d: &d
    - *c
    - *c
    - *c
    - *c
    - *c
    - *c
    - *c
    - *c
    - *c
  e: &e
    - *d
    - *d
    - *d
    - *d
    - *d
    - *d
    - *d
    - *d
    - *d
  f: &f
    - *e
    - *e
    - *e
    - *e
    - *e
    - *e
    - *e
    - *e
    - *e
  """

  describe "read_from_string/2" do
    test "parses valid YAML mappings" do
      assert {:ok, %{"name" => "nous", "items" => [1, 2, 3]}} =
               YAML.read_from_string("name: nous\nitems: [1, 2, 3]\n")
    end

    test "rejects oversized input before parsing" do
      oversized = "key: " <> String.duplicate("a", 128)

      assert {:error, %YamlElixir.ParsingError{type: :max_bytes_exceeded} = error} =
               YAML.read_from_string(oversized, max_bytes: 64)

      assert Exception.message(error) =~ "exceeds maximum size of 64 bytes"
    end

    test "rejects YAML alias bombs via max_nodes" do
      assert {:error, %YamlElixir.ParsingError{type: :max_nodes_exceeded}} =
               YAML.read_from_string(@alias_bomb, max_nodes: 500)
    end

    test "rejects YAML alias bombs under default max_nodes" do
      assert {:error, %YamlElixir.ParsingError{type: :max_nodes_exceeded}} =
               YAML.read_from_string(@alias_bomb)
    end

    test "validates max_bytes and max_nodes options" do
      assert_raise ArgumentError, fn -> YAML.read_from_string("a: 1", max_bytes: 0) end
      assert_raise ArgumentError, fn -> YAML.read_from_string("a: 1", max_nodes: -1) end
    end
  end

  describe "read_all_from_string/2 with reject_duplicate_keys: true" do
    test "distinguishes empty maps from empty lists in a single parse" do
      assert {:ok, [%{"empty_map" => %{}, "empty_list" => []}]} =
               YAML.read_all_from_string(
                 "empty_map: {}\nempty_list: []\n",
                 reject_duplicate_keys: true
               )
    end

    test "rejects duplicate keys at top level and nested depths" do
      assert {:error, %YamlElixir.ParsingError{type: :duplicate_key, message: msg}} =
               YAML.read_all_from_string("a: 1\na: 2\n", reject_duplicate_keys: true)

      assert msg =~ "duplicate field \"a\""

      nested = "outer:\n  k: 1\n  k: 2\n"

      assert {:error, %YamlElixir.ParsingError{type: :duplicate_key, message: nested_msg}} =
               YAML.read_all_from_string(nested, reject_duplicate_keys: true)

      assert nested_msg =~ "duplicate field \"k\""
    end

    test "enforces max_nodes on alias bombs in strict unique mode" do
      assert {:error, %YamlElixir.ParsingError{type: :max_nodes_exceeded}} =
               YAML.read_all_from_string(@alias_bomb,
                 reject_duplicate_keys: true,
                 max_nodes: 500
               )
    end
  end

  describe "read_from_file/2" do
    @tag :tmp_dir
    test "rejects oversized files via stat before parsing", %{tmp_dir: dir} do
      path = Path.join(dir, "big.yaml")
      File.write!(path, "data: " <> String.duplicate("x", 200))

      assert {:error, %YamlElixir.ParsingError{type: :max_bytes_exceeded}} =
               YAML.read_from_file(path, max_bytes: 100)
    end

    @tag :tmp_dir
    test "returns FileNotFoundError for missing files", %{tmp_dir: dir} do
      assert {:error, %YamlElixir.FileNotFoundError{}} =
               YAML.read_from_file(Path.join(dir, "missing.yaml"))
    end
  end

  describe "CanonicalJSON span-slicing escape and plain/1" do
    test "encodes unescaped, escaped, control, and multibyte UTF-8 strings accurately" do
      assert CanonicalJSON.encode("") == ~s("")
      assert CanonicalJSON.encode("plain ascii 123") == ~s("plain ascii 123")
      assert CanonicalJSON.encode("a\nb") == ~s("a\\nb")
      assert CanonicalJSON.encode("\n\t\"\\\b\f\r") == ~s("\\n\\t\\"\\\\\\b\\f\\r")
      assert CanonicalJSON.encode(<<0, 1, 0x1F>>) == ~s("\\u0000\\u0001\\u001f")
      assert CanonicalJSON.encode("café \"ok\" 🚀\nend") == ~s("café \\"ok\\" 🚀\\nend")
    end

    test "plain/1 converts atoms, tuples, dates, and maps into JSON-native terms" do
      assert CanonicalJSON.plain(%{a: :ok, b: {1, 2}, c: ~D[2026-12-10]}) == %{
               "a" => "ok",
               "b" => [1, 2],
               "c" => "2026-12-10"
             }
    end
  end
end
