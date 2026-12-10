defmodule Nous.YAMLTest do
  use ExUnit.Case, async: true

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

    test "validates max_bytes and max_nodes options and accepts :infinity" do
      assert_raise ArgumentError, fn -> YAML.read_from_string("a: 1", max_bytes: 0) end
      assert_raise ArgumentError, fn -> YAML.read_from_string("a: 1", max_nodes: -1) end

      assert {:ok, %{"a" => 1}} =
               YAML.read_from_string("a: 1", max_bytes: :infinity, max_nodes: :infinity)
    end

    test "rejects :atoms option and never mints atoms for YAML keys" do
      assert_raise ArgumentError, ~r/:atoms/, fn ->
        YAML.read_from_string("a: 1", atoms: true)
      end

      unique_key = "yaml_unminted_key_#{System.unique_integer([:positive])}"
      assert {:ok, %{^unique_key => 42}} = YAML.read_from_string("#{unique_key}: 42\n")
      assert_raise ArgumentError, fn -> String.to_existing_atom(unique_key) end
    end

    test "supports reject_duplicate_keys: true on single-document reads" do
      assert {:error, %YamlElixir.ParsingError{type: :duplicate_key}} =
               YAML.read_from_string("a: 1\na: 2\n", reject_duplicate_keys: true)

      assert {:ok, %{"b" => 2}} =
               YAML.read_from_string("---\na: 1\n---\nb: 2\n", reject_duplicate_keys: true)

      assert {:ok, %{}} = YAML.read_from_string("", reject_duplicate_keys: true)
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
    test "returns FileNotFoundError for missing files and non-regular files", %{tmp_dir: dir} do
      assert {:error, %YamlElixir.FileNotFoundError{}} =
               YAML.read_from_file(Path.join(dir, "missing.yaml"))

      assert {:error, %YamlElixir.FileNotFoundError{}} = YAML.read_from_file(dir)
    end

    @tag :tmp_dir
    test "supports reject_duplicate_keys: true on read_from_file/2 and read_all_from_file/2", %{
      tmp_dir: dir
    } do
      multi = Path.join(dir, "multi.yaml")
      File.write!(multi, "---\na: 1\n---\nb: [1, 2]\n")

      assert {:ok, [%{"a" => 1}, %{"b" => [1, 2]}]} =
               YAML.read_all_from_file(multi, reject_duplicate_keys: true)

      dup = Path.join(dir, "dup.yaml")
      File.write!(dup, "x: 1\nx: 2\n")

      assert {:error, %YamlElixir.ParsingError{type: :duplicate_key}} =
               YAML.read_from_file(dup, reject_duplicate_keys: true)

      assert {:error, %YamlElixir.ParsingError{type: :duplicate_key}} =
               YAML.read_all_from_file(dup, reject_duplicate_keys: true)
    end
  end
end

defmodule Nous.YAMLConfigTest do
  use ExUnit.Case, async: false

  alias Nous.YAML

  setup do
    prev_bytes = Application.fetch_env(:nous, :yaml_max_bytes)
    prev_nodes = Application.fetch_env(:nous, :yaml_max_nodes)

    on_exit(fn ->
      case prev_bytes do
        {:ok, v} -> Application.put_env(:nous, :yaml_max_bytes, v)
        :error -> Application.delete_env(:nous, :yaml_max_bytes)
      end

      case prev_nodes do
        {:ok, v} -> Application.put_env(:nous, :yaml_max_nodes, v)
        :error -> Application.delete_env(:nous, :yaml_max_nodes)
      end
    end)

    :ok
  end

  test "reads default limits from application env" do
    Application.put_env(:nous, :yaml_max_bytes, 32)
    Application.put_env(:nous, :yaml_max_nodes, 10)

    assert YAML.max_bytes() == 32
    assert YAML.max_nodes() == 10

    assert {:error, %YamlElixir.ParsingError{type: :max_bytes_exceeded}} =
             YAML.read_from_string("k: " <> String.duplicate("x", 40))
  end
end
