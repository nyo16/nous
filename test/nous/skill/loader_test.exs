defmodule Nous.Skill.LoaderTest do
  use ExUnit.Case, async: true

  alias Nous.Skill.Loader

  describe "parse_frontmatter/1" do
    test "parses YAML frontmatter" do
      content = """
      ---
      name: test_skill
      description: A test skill
      tags: [code, review]
      ---

      Skill instructions here.
      """

      assert {:ok, metadata, body} = Loader.parse_frontmatter(content)
      assert metadata["name"] == "test_skill"
      assert metadata["description"] == "A test skill"
      assert metadata["tags"] == ["code", "review"]
      assert String.contains?(body, "Skill instructions here.")
    end

    test "handles content without frontmatter" do
      content = "Just plain instructions"
      assert {:ok, %{}, body} = Loader.parse_frontmatter(content)
      assert body == "Just plain instructions"
    end

    test "handles empty frontmatter" do
      content = """
      ---
      ---
      Instructions after empty frontmatter.
      """

      # YamlElixir returns nil for empty YAML
      result = Loader.parse_frontmatter(content)
      # Either ok with empty map or error is acceptable
      assert match?({:ok, _, _}, result) or match?({:error, _}, result)
    end
  end

  describe "parse_skill/2" do
    test "creates skill from markdown with frontmatter" do
      content = """
      ---
      name: code_review
      description: Reviews code for quality
      tags: [code, review]
      group: review
      activation: auto
      priority: 50
      ---

      You are a code review specialist.
      """

      assert {:ok, skill} = Loader.parse_skill(content, "/path/to/skill.md")
      assert skill.name == "code_review"
      assert skill.description == "Reviews code for quality"
      assert skill.tags == [:code, :review]
      assert skill.group == :review
      assert skill.activation == :auto
      assert skill.priority == 50
      assert skill.source == :file
      assert skill.source_ref == "/path/to/skill.md"
      assert String.contains?(skill.instructions, "code review specialist")
    end

    test "uses filename as name when not specified" do
      content = "Just instructions, no frontmatter"
      assert {:ok, skill} = Loader.parse_skill(content, "/path/to/my_skill.md")
      assert skill.name == "my_skill"
    end

    test "defaults to manual activation" do
      content = """
      ---
      name: test
      ---
      Instructions
      """

      assert {:ok, skill} = Loader.parse_skill(content)
      assert skill.activation == :manual
    end

    test "parses allowed_tools" do
      content = """
      ---
      name: test
      allowed_tools: [read_file, grep, glob]
      ---
      Instructions
      """

      assert {:ok, skill} = Loader.parse_skill(content)
      assert skill.allowed_tools == ["read_file", "grep", "glob"]
    end

    test "parses a comma/space-separated allowed_tools string instead of dropping it" do
      content = """
      ---
      name: test
      allowed_tools: read_file, grep
      ---
      Instructions
      """

      assert {:ok, skill} = Loader.parse_skill(content)
      assert skill.allowed_tools == ["read_file", "grep"]
    end

    test "rejects malformed fields before they reach matching or tool selection" do
      for field <- [
            "name: false",
            "description: {key: value}",
            "model_override: [openai:a]",
            "priority: '100'",
            "group: 1",
            "activation: [auto]",
            "activation: sometimes",
            "tags: code",
            "tags: [code, 7]",
            "tools: file_read",
            "allowed_tools: {read_file: true}",
            "allowed_tools: [read_file, false]"
          ] do
        assert {:error, :invalid_frontmatter} = Loader.parse_skill("---\n#{field}\n---\nBody"),
               field
      end
    end

    test "a present but empty allowed_tools allows nothing" do
      for value <- ["", " ~", " null"] do
        log =
          ExUnit.CaptureLog.capture_log(fn ->
            assert {:ok, skill} =
                     Loader.parse_skill("---\nname: test\nallowed_tools:#{value}\n---\nI\n")

            assert skill.allowed_tools == [], inspect(value)
          end)

        assert log =~ "Empty allowed_tools"
      end
    end

    test "omitted allowed_tools stays unrestricted" do
      assert {:ok, skill} = Loader.parse_skill("---\nname: test\n---\nInstructions\n")
      assert skill.allowed_tools == nil
    end
  end

  @tag :tmp_dir
  @tag :capture_log
  test "single-file and directory loading refuse oversized files and symlinks", %{tmp_dir: dir} do
    path = Path.join(dir, "big.md")
    limit = 5 * 1024 * 1024
    File.open!(path, [:write], fn file -> :ok = :file.pwrite(file, limit, "x") end)

    assert {:error, {:read_failed, ^path, {:max_bytes_exceeded, size, ^limit}}} =
             Loader.load_file(path)

    assert size == limit + 1

    target = Path.join(dir, "target.txt")
    link = Path.join(dir, "link.md")
    File.write!(target, "not a skill")
    File.ln_s!(target, link)

    assert {:error, {:read_failed, ^link, {:not_regular_file, :symlink}}} = Loader.load_file(link)
    assert Loader.load_directory(dir) == []
  end

  describe "load_directory/1" do
    # @tag :tmp_dir instead of a random-suffixed dir under System.tmp_dir!():
    # the old `after` block deleted `nous_skill_test_*`, i.e. sibling runs'
    # directories too (another `mix test` on the same machine, or a retry).
    @tag :tmp_dir
    test "loads skills from directory", %{tmp_dir: tmp_dir} do
      File.write!(Path.join(tmp_dir, "skill_a.md"), """
      ---
      name: skill_a
      description: First skill
      ---
      Instructions for skill A
      """)

      File.write!(Path.join(tmp_dir, "skill_b.md"), """
      ---
      name: skill_b
      description: Second skill
      ---
      Instructions for skill B
      """)

      skills = Loader.load_directory(tmp_dir)
      assert length(skills) == 2
      names = Enum.map(skills, & &1.name) |> Enum.sort()
      assert names == ["skill_a", "skill_b"]
    end

    test "returns empty list for non-existent directory" do
      assert Loader.load_directory("/non/existent/path") == []
    end
  end
end
