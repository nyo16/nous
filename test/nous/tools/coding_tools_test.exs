defmodule Nous.Tools.CodingToolsTest do
  use ExUnit.Case, async: true

  alias Nous.Tools.{Bash, FileRead, FileWrite, FileEdit, FileGlob, FileGrep}

  # Shared test context
  @test_dir System.tmp_dir!()
            |> Path.join("nous_coding_tools_test_#{System.unique_integer([:positive])}")

  setup_all do
    File.mkdir_p!(@test_dir)

    File.write!(
      Path.join(@test_dir, "hello.txt"),
      "Hello World\nThis is line 2\nGoodbye World\n"
    )

    File.write!(
      Path.join(@test_dir, "sample.ex"),
      "defmodule Sample do\n  def greet, do: :hello\nend\n"
    )

    File.mkdir_p!(Path.join(@test_dir, "nested"))
    File.write!(Path.join(@test_dir, "nested/deep.txt"), "deep content\n")

    on_exit(fn -> File.rm_rf!(@test_dir) end)
    :ok
  end

  # All file tools now require an in-workspace path; tests scope the workspace
  # to the same tmp dir they create fixtures under.
  defp ctx, do: Nous.RunContext.new(%{workspace_root: @test_dir})

  # -- Bash --

  describe "Bash" do
    test "metadata" do
      meta = Bash.metadata()
      assert meta.name == "bash"
      assert meta.category == :execute
      assert meta.requires_approval == true
    end

    test "executes echo command" do
      assert {:ok, output} = Bash.execute(ctx(), %{"command" => "echo hello"})
      assert String.trim(output) == "hello"
    end

    test "returns non-zero exit code output" do
      assert {:ok, output} = Bash.execute(ctx(), %{"command" => "exit 42"})
      assert output =~ "Exit code: 42"
    end

    test "timeout returns error" do
      assert {:error, msg} = Bash.execute(ctx(), %{"command" => "sleep 10", "timeout" => 100})
      assert msg =~ "timed out"
    end

    test "a requested timeout may lower the command budget but not raise it" do
      # The %Tool{} deadline is fixed above the budget so the inner timeout wins
      # and names what happened; a model that could raise the budget past that
      # deadline would get the executor's opaque kill instead.
      assert Bash.command_timeout(%{"timeout" => 5_000}) == 5_000
      assert Bash.command_timeout(%{"timeout" => 10_000_000}) == Bash.command_timeout(%{})
      assert Bash.command_timeout(%{"timeout" => "120000"}) == Bash.command_timeout(%{})
    end
  end

  # -- FileRead --

  describe "FileRead" do
    test "metadata" do
      meta = FileRead.metadata()
      assert meta.name == "file_read"
      assert meta.category == :read
      assert meta.requires_approval == false
    end

    test "reads a file with line numbers" do
      path = Path.join(@test_dir, "hello.txt")
      assert {:ok, output} = FileRead.execute(ctx(), %{"file_path" => path})
      assert output =~ "1\tHello World"
      assert output =~ "2\tThis is line 2"
    end

    test "respects offset and limit" do
      path = Path.join(@test_dir, "hello.txt")

      assert {:ok, output} =
               FileRead.execute(ctx(), %{"file_path" => path, "offset" => 2, "limit" => 1})

      assert output == "2\tThis is line 2"
    end

    test "returns error for missing file" do
      # Use an in-workspace nonexistent path so PathGuard accepts it and we
      # fall through to File.read's error.
      assert {:error, msg} = FileRead.execute(ctx(), %{"file_path" => "no_such_file.txt"})
      assert msg =~ "Failed to read"
    end

    test "rejects path outside workspace root" do
      assert {:error, msg} = FileRead.execute(ctx(), %{"file_path" => "/etc/passwd"})
      assert msg =~ "escapes the workspace"
    end
  end

  # -- FileWrite --

  describe "FileWrite" do
    test "metadata" do
      meta = FileWrite.metadata()
      assert meta.name == "file_write"
      assert meta.category == :write
      assert meta.requires_approval == true
    end

    test "writes a file" do
      path = Path.join(@test_dir, "new_file.txt")

      assert {:ok, msg} =
               FileWrite.execute(ctx(), %{"file_path" => path, "content" => "test content"})

      assert msg =~ "Wrote"
      assert File.read!(path) == "test content"
      File.rm!(path)
    end

    test "creates parent directories" do
      path = Path.join(@test_dir, "new_dir/sub/file.txt")
      assert {:ok, _} = FileWrite.execute(ctx(), %{"file_path" => path, "content" => "deep"})
      assert File.read!(path) == "deep"
      File.rm_rf!(Path.join(@test_dir, "new_dir"))
    end

    # AGENTS.md invariant 3: file tools enforce a workspace root via PathGuard.
    # FileRead's escape test is at the top of this file; a *write* escape is
    # strictly worse, so both the absolute and the relative-traversal form are
    # pinned here. Deleting the `Nous.PathGuard.validate/2` call in
    # lib/nous/tools/file_write.ex fails both.
    test "rejects an absolute path outside the workspace root and writes nothing" do
      target =
        Path.join(System.tmp_dir!(), "nous_write_escape_#{System.unique_integer([:positive])}")

      refute File.exists?(target)

      assert {:error, msg} =
               FileWrite.execute(ctx(), %{"file_path" => target, "content" => "pwned"})

      assert msg =~ "escapes the workspace root"

      # Asserting the return value alone would still pass if the tool errored
      # *after* writing, so pin the side effect that must never happen.
      refute File.exists?(target)
    end

    test "rejects a ../../ relative traversal and writes nothing" do
      name = "nous_write_traversal_#{System.unique_integer([:positive])}"
      target = Path.expand("../../#{name}", @test_dir)
      refute File.exists?(target)

      assert {:error, msg} =
               FileWrite.execute(ctx(), %{"file_path" => "../../#{name}", "content" => "pwned"})

      assert msg =~ "escapes the workspace root"
      refute File.exists?(target)
    end
  end

  # -- FileEdit --

  describe "FileEdit" do
    test "metadata" do
      meta = FileEdit.metadata()
      assert meta.name == "file_edit"
      assert meta.category == :write
      assert meta.requires_approval == true
    end

    test "replaces unique string" do
      path = Path.join(@test_dir, "edit_test.txt")
      File.write!(path, "Hello World\nThis is unique\nGoodbye\n")

      assert {:ok, msg} =
               FileEdit.execute(ctx(), %{
                 "file_path" => path,
                 "old_string" => "This is unique",
                 "new_string" => "This was replaced"
               })

      assert msg =~ "Edited"
      assert File.read!(path) =~ "This was replaced"
      File.rm!(path)
    end

    test "fails on non-unique string without replace_all" do
      path = Path.join(@test_dir, "edit_dup.txt")
      File.write!(path, "World World World")

      assert {:error, msg} =
               FileEdit.execute(ctx(), %{
                 "file_path" => path,
                 "old_string" => "World",
                 "new_string" => "Earth"
               })

      assert msg =~ "found 3 times"
      File.rm!(path)
    end

    test "replace_all replaces all occurrences" do
      path = Path.join(@test_dir, "edit_all.txt")
      File.write!(path, "World World World")

      assert {:ok, _} =
               FileEdit.execute(ctx(), %{
                 "file_path" => path,
                 "old_string" => "World",
                 "new_string" => "Earth",
                 "replace_all" => true
               })

      assert File.read!(path) == "Earth Earth Earth"
      File.rm!(path)
    end

    test "fails when old_string not found" do
      path = Path.join(@test_dir, "hello.txt")

      assert {:error, msg} =
               FileEdit.execute(ctx(), %{
                 "file_path" => path,
                 "old_string" => "NONEXISTENT",
                 "new_string" => "replacement"
               })

      assert msg =~ "not found"
    end

    # As for FileWrite: deleting the `Nous.PathGuard.validate/2` call in
    # lib/nous/tools/file_edit.ex fails all three of these. The sentinel files
    # live outside the workspace root, so an unguarded FileEdit would rewrite
    # them and the content assertions would catch it.
    test "rejects an absolute path outside the workspace root and leaves the file untouched" do
      outside =
        Path.join(System.tmp_dir!(), "nous_edit_escape_#{System.unique_integer([:positive])}")

      File.write!(outside, "SENTINEL\n")
      on_exit(fn -> File.rm_rf!(outside) end)

      assert {:error, msg} =
               FileEdit.execute(ctx(), %{
                 "file_path" => outside,
                 "old_string" => "SENTINEL",
                 "new_string" => "PWNED"
               })

      assert msg =~ "escapes the workspace root"
      assert File.read!(outside) == "SENTINEL\n"
    end

    test "rejects a ../ relative traversal and leaves the file untouched" do
      name = "nous_edit_traversal_#{System.unique_integer([:positive])}"
      outside = Path.expand("../#{name}", @test_dir)
      File.write!(outside, "SENTINEL\n")
      on_exit(fn -> File.rm_rf!(outside) end)

      assert {:error, msg} =
               FileEdit.execute(ctx(), %{
                 "file_path" => "../#{name}",
                 "old_string" => "SENTINEL",
                 "new_string" => "PWNED"
               })

      assert msg =~ "escapes the workspace root"
      assert File.read!(outside) == "SENTINEL\n"
    end

    test "rejects a ../../ relative traversal before it ever reads the file" do
      # A missing-file failure would report "Failed to access"; asserting the
      # PathGuard wording proves the escape is refused at the guard rather than
      # by File.read/1 happening to miss.
      name = "nous_edit_deep_#{System.unique_integer([:positive])}"

      assert {:error, msg} =
               FileEdit.execute(ctx(), %{
                 "file_path" => "../../#{name}",
                 "old_string" => "a",
                 "new_string" => "b"
               })

      assert msg =~ "escapes the workspace root"
      refute File.exists?(Path.expand("../../#{name}", @test_dir))
    end
  end

  # -- FileGlob --

  describe "FileGlob" do
    test "metadata" do
      meta = FileGlob.metadata()
      assert meta.name == "file_glob"
      assert meta.category == :search
      assert meta.requires_approval == false
    end

    test "finds files matching pattern" do
      assert {:ok, output} =
               FileGlob.execute(ctx(), %{"pattern" => "**/*.txt", "path" => @test_dir})

      assert output =~ "hello.txt"
      assert output =~ "deep.txt"
    end

    test "finds .ex files" do
      assert {:ok, output} =
               FileGlob.execute(ctx(), %{"pattern" => "*.ex", "path" => @test_dir})

      assert output =~ "sample.ex"
    end

    test "returns message when no matches" do
      assert {:ok, output} =
               FileGlob.execute(ctx(), %{"pattern" => "*.xyz", "path" => @test_dir})

      assert output =~ "No files matched"
    end
  end

  # -- FileGrep --

  describe "FileGrep" do
    test "metadata" do
      meta = FileGrep.metadata()
      assert meta.name == "file_grep"
      assert meta.category == :search
      assert meta.requires_approval == false
    end

    test "finds files with matches" do
      assert {:ok, output} =
               FileGrep.execute(ctx(), %{"pattern" => "defmodule", "path" => @test_dir})

      assert output =~ "sample.ex"
    end

    test "content mode shows line numbers" do
      assert {:ok, output} =
               FileGrep.execute(ctx(), %{
                 "pattern" => "Hello",
                 "path" => @test_dir,
                 "output_mode" => "content"
               })

      assert output =~ ":1:"
      assert output =~ "Hello World"
    end

    test "count mode shows match counts" do
      assert {:ok, output} =
               FileGrep.execute(ctx(), %{
                 "pattern" => "World",
                 "path" => Path.join(@test_dir, "hello.txt"),
                 "output_mode" => "count"
               })

      # rg returns just "2" for a single file, Elixir fallback returns "path:2"
      assert output =~ "2"
    end

    test "returns no matches message" do
      assert {:ok, output} =
               FileGrep.execute(ctx(), %{
                 "pattern" => "ZZZZZZNONEXISTENT",
                 "path" => @test_dir
               })

      assert output =~ "No matches"
    end

    test "returns error for invalid regex" do
      result = FileGrep.execute(ctx(), %{"pattern" => "[invalid", "path" => @test_dir})

      # rg returns its own error format, Elixir fallback returns "Invalid regex"
      case result do
        {:error, msg} -> assert msg =~ "regex" or msg =~ "Invalid"
        _ -> flunk("Expected {:error, _} but got #{inspect(result)}")
      end
    end

    # SECURITY: the LLM controls `pattern`/`glob`. Without a `--` terminator and
    # `--regexp`, rg reinterprets a leading-dash pattern as a flag (e.g. `-f`
    # reads patterns from an arbitrary file; `--pre` runs a preprocessor),
    # escaping the PathGuard workspace jail.
    test "rg flag injection in pattern cannot read files outside the workspace" do
      assert {:ok, output} =
               FileGrep.execute(ctx(), %{"pattern" => "-f/etc/passwd", "path" => @test_dir})

      refute output =~ "root:"
      assert output =~ "No matches"
    end

    @tag :tmp_dir
    test "rg --pre preprocessor injection is neutralized", %{tmp_dir: tmp_dir} do
      fixture = Path.join(tmp_dir, "flags.txt")
      File.write!(fixture, "safe line\nliteral --pre=/bin/cat marker\n")
      tmp_ctx = Nous.RunContext.new(%{workspace_root: tmp_dir})

      assert {:ok, output} =
               FileGrep.execute(tmp_ctx, %{
                 "pattern" => "--pre=/bin/cat",
                 "path" => tmp_dir,
                 "output_mode" => "content"
               })

      assert output =~ "flags.txt"
      assert output =~ "literal --pre=/bin/cat marker"
    end

    test "glob flag injection is consumed as a value, not a flag" do
      # "--debug" must be passed as the VALUE of --glob, not interpreted as an
      # rg flag. As a glob it matches no file in @test_dir, so the search yields
      # no matches. If it leaked through as a flag, rg would instead search all
      # files and find "World" (or error on an unknown flag) — either of which
      # this assertion now catches.
      assert {:ok, output} =
               FileGrep.execute(ctx(), %{
                 "pattern" => "World",
                 "path" => @test_dir,
                 "glob" => "--debug"
               })

      assert output =~ "No matches"
      refute output =~ "World"
    end
  end
end
