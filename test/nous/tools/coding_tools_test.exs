defmodule Nous.Tools.CodingToolsTest do
  use ExUnit.Case, async: true

  alias Nous.Tools.{Bash, FileRead, FileWrite, FileEdit, FileGlob, FileGrep}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    root = Path.join(dir, "fixtures/workspace")
    File.mkdir_p!(root)

    File.write!(
      Path.join(root, "hello.txt"),
      "Hello World\nThis is line 2\nGoodbye World\n"
    )

    File.write!(
      Path.join(root, "sample.ex"),
      "defmodule Sample do\n  def greet, do: :hello\nend\n"
    )

    File.mkdir_p!(Path.join(root, "nested"))
    File.write!(Path.join(root, "nested/deep.txt"), "deep content\n")

    {:ok, ctx: Nous.RunContext.new(%{workspace_root: root}), root: root}
  end

  # -- Bash --

  describe "Bash" do
    test "metadata" do
      meta = Bash.metadata()
      assert meta.name == "bash"
      assert meta.category == :execute
      assert meta.requires_approval == true
    end

    test "executes echo command", %{ctx: ctx} do
      assert {:ok, output} = Bash.execute(ctx, %{"command" => "echo hello"})
      assert String.trim(output) == "hello"
    end

    test "returns non-zero exit code output", %{ctx: ctx} do
      assert {:ok, output} = Bash.execute(ctx, %{"command" => "exit 42"})
      assert output =~ "Exit code: 42"
    end

    test "timeout returns error", %{ctx: ctx} do
      assert {:error, msg} = Bash.execute(ctx, %{"command" => "sleep 10", "timeout" => 100})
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

    test "reads a file with line numbers", %{ctx: ctx, root: root} do
      path = Path.join(root, "hello.txt")
      assert {:ok, output} = FileRead.execute(ctx, %{"file_path" => path})
      assert output =~ "1\tHello World"
      assert output =~ "2\tThis is line 2"
    end

    test "respects offset and limit", %{ctx: ctx, root: root} do
      path = Path.join(root, "hello.txt")

      assert {:ok, output} =
               FileRead.execute(ctx, %{"file_path" => path, "offset" => 2, "limit" => 1})

      assert output == "2\tThis is line 2"
    end

    test "returns error for missing file", %{ctx: ctx} do
      # Use an in-workspace nonexistent path so PathGuard accepts it and we
      # fall through to File.read's error.
      assert {:error, msg} = FileRead.execute(ctx, %{"file_path" => "no_such_file.txt"})
      assert msg =~ "Failed to read"
    end

    test "rejects path outside workspace root", %{ctx: ctx} do
      assert {:error, msg} = FileRead.execute(ctx, %{"file_path" => "/etc/passwd"})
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

    test "writes a file", %{ctx: ctx, root: root} do
      path = Path.join(root, "new_file.txt")

      assert {:ok, msg} =
               FileWrite.execute(ctx, %{"file_path" => path, "content" => "test content"})

      assert msg =~ "Wrote"
      assert File.read!(path) == "test content"
      File.rm!(path)
    end

    test "creates parent directories", %{ctx: ctx, root: root} do
      path = Path.join(root, "new_dir/sub/file.txt")
      assert {:ok, _} = FileWrite.execute(ctx, %{"file_path" => path, "content" => "deep"})
      assert File.read!(path) == "deep"
      File.rm_rf!(Path.join(root, "new_dir"))
    end

    # AGENTS.md invariant 3: file tools enforce a workspace root via PathGuard.
    # FileRead's escape test is at the top of this file; a *write* escape is
    # strictly worse, so both the absolute and the relative-traversal form are
    # pinned here. Deleting the `Nous.PathGuard.validate/2` call in
    # lib/nous/tools/file_write.ex fails both.
    test "rejects an absolute path outside the workspace root and writes nothing", %{
      ctx: ctx,
      root: root
    } do
      target =
        Path.expand("../write_escape", root)

      refute File.exists?(target)

      assert {:error, msg} =
               FileWrite.execute(ctx, %{"file_path" => target, "content" => "pwned"})

      assert msg =~ "escapes the workspace root"

      # Asserting the return value alone would still pass if the tool errored
      # *after* writing, so pin the side effect that must never happen.
      refute File.exists?(target)
    end

    test "rejects a ../../ relative traversal and writes nothing", %{ctx: ctx, root: root} do
      name = "nous_write_traversal_#{System.unique_integer([:positive])}"
      target = Path.expand("../../#{name}", root)
      refute File.exists?(target)

      assert {:error, msg} =
               FileWrite.execute(ctx, %{"file_path" => "../../#{name}", "content" => "pwned"})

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

    test "refuses oversized input and expanded replacements without changing the file", %{
      ctx: ctx,
      root: root
    } do
      path = Path.join(root, "edit_limit.txt")
      on_exit(fn -> File.rm!(path) end)

      File.open!(path, [:write, :binary], fn file ->
        :ok = :file.pwrite(file, 10 * 1024 * 1024, "x")
      end)

      args = %{"file_path" => path, "old_string" => "x", "new_string" => ""}
      assert {:error, reason} = FileEdit.execute(ctx, args)
      assert reason =~ "10 MB cap"
      assert File.stat!(path).size == 10 * 1024 * 1024 + 1

      File.write!(path, "xxxx")

      expanded = %{"new_string" => String.duplicate("z", 2_700_000), "replace_all" => true}
      assert {:error, reason} = FileEdit.execute(ctx, Map.merge(args, expanded))

      assert reason =~ "10 MB cap"
      assert File.read!(path) == "xxxx"
    end

    test "replaces unique string", %{ctx: ctx, root: root} do
      path = Path.join(root, "edit_test.txt")
      File.write!(path, "Hello World\nThis is unique\nGoodbye\n")

      assert {:ok, msg} =
               FileEdit.execute(ctx, %{
                 "file_path" => path,
                 "old_string" => "This is unique",
                 "new_string" => "This was replaced"
               })

      assert msg =~ "Edited"
      assert File.read!(path) =~ "This was replaced"
      File.rm!(path)
    end

    test "fails on non-unique string without replace_all", %{ctx: ctx, root: root} do
      path = Path.join(root, "edit_dup.txt")
      File.write!(path, "World World World")

      assert {:error, msg} =
               FileEdit.execute(ctx, %{
                 "file_path" => path,
                 "old_string" => "World",
                 "new_string" => "Earth"
               })

      assert msg =~ "found 3 times"
      File.rm!(path)
    end

    test "replace_all replaces all occurrences", %{ctx: ctx, root: root} do
      path = Path.join(root, "edit_all.txt")
      File.write!(path, "World World World")

      assert {:ok, _} =
               FileEdit.execute(ctx, %{
                 "file_path" => path,
                 "old_string" => "World",
                 "new_string" => "Earth",
                 "replace_all" => true
               })

      assert File.read!(path) == "Earth Earth Earth"
      File.rm!(path)
    end

    test "fails when old_string not found", %{ctx: ctx, root: root} do
      path = Path.join(root, "hello.txt")

      assert {:error, msg} =
               FileEdit.execute(ctx, %{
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
    test "rejects an absolute path outside the workspace root and leaves the file untouched", %{
      ctx: ctx,
      root: root
    } do
      outside =
        Path.expand("../edit_escape", root)

      File.write!(outside, "SENTINEL\n")
      on_exit(fn -> File.rm_rf!(outside) end)

      assert {:error, msg} =
               FileEdit.execute(ctx, %{
                 "file_path" => outside,
                 "old_string" => "SENTINEL",
                 "new_string" => "PWNED"
               })

      assert msg =~ "escapes the workspace root"
      assert File.read!(outside) == "SENTINEL\n"
    end

    test "rejects a ../ relative traversal and leaves the file untouched", %{ctx: ctx, root: root} do
      name = "nous_edit_traversal_#{System.unique_integer([:positive])}"
      outside = Path.expand("../#{name}", root)
      File.write!(outside, "SENTINEL\n")
      on_exit(fn -> File.rm_rf!(outside) end)

      assert {:error, msg} =
               FileEdit.execute(ctx, %{
                 "file_path" => "../#{name}",
                 "old_string" => "SENTINEL",
                 "new_string" => "PWNED"
               })

      assert msg =~ "escapes the workspace root"
      assert File.read!(outside) == "SENTINEL\n"
    end

    test "rejects a ../../ relative traversal before it ever reads the file", %{
      ctx: ctx,
      root: root
    } do
      # A missing-file failure would report "Failed to access"; asserting the
      # PathGuard wording proves the escape is refused at the guard rather than
      # by File.read/1 happening to miss.
      name = "nous_edit_deep_#{System.unique_integer([:positive])}"

      assert {:error, msg} =
               FileEdit.execute(ctx, %{
                 "file_path" => "../../#{name}",
                 "old_string" => "a",
                 "new_string" => "b"
               })

      assert msg =~ "escapes the workspace root"
      refute File.exists?(Path.expand("../../#{name}", root))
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

    test "finds files matching pattern", %{ctx: ctx, root: root} do
      assert {:ok, output} =
               FileGlob.execute(ctx, %{"pattern" => "**/*.txt", "path" => root})

      assert output =~ "hello.txt"
      assert output =~ "deep.txt"
    end

    test "finds .ex files", %{ctx: ctx, root: root} do
      assert {:ok, output} =
               FileGlob.execute(ctx, %{"pattern" => "*.ex", "path" => root})

      assert output =~ "sample.ex"
    end

    test "returns message when no matches", %{ctx: ctx, root: root} do
      assert {:ok, output} =
               FileGlob.execute(ctx, %{"pattern" => "*.xyz", "path" => root})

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

    test "finds files with matches", %{ctx: ctx, root: root} do
      assert {:ok, output} =
               FileGrep.execute(ctx, %{"pattern" => "defmodule", "path" => root})

      assert output =~ "sample.ex"
    end

    test "content mode shows line numbers", %{ctx: ctx, root: root} do
      assert {:ok, output} =
               FileGrep.execute(ctx, %{
                 "pattern" => "Hello",
                 "path" => root,
                 "output_mode" => "content"
               })

      assert output =~ ":1:"
      assert output =~ "Hello World"
    end

    test "count mode shows match counts", %{ctx: ctx, root: root} do
      assert {:ok, output} =
               FileGrep.execute(ctx, %{
                 "pattern" => "World",
                 "path" => Path.join(root, "hello.txt"),
                 "output_mode" => "count"
               })

      # rg returns just "2" for a single file, Elixir fallback returns "path:2"
      assert output =~ "2"
    end

    test "returns no matches message", %{ctx: ctx, root: root} do
      assert {:ok, output} =
               FileGrep.execute(ctx, %{
                 "pattern" => "ZZZZZZNONEXISTENT",
                 "path" => root
               })

      assert output =~ "No matches"
    end

    test "returns error for invalid regex", %{ctx: ctx, root: root} do
      result = FileGrep.execute(ctx, %{"pattern" => "[invalid", "path" => root})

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
    test "rg flag injection in pattern cannot read files outside the workspace", %{
      ctx: ctx,
      root: root
    } do
      assert {:ok, output} =
               FileGrep.execute(ctx, %{"pattern" => "-f/etc/passwd", "path" => root})

      refute output =~ "root:"
      assert output =~ "No matches"
    end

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

    test "glob flag injection is consumed as a value, not a flag", %{ctx: ctx, root: root} do
      # "--debug" must be passed as the VALUE of --glob, not interpreted as an
      # rg flag. As a glob it matches no file in root, so the search yields
      # no matches. If it leaked through as a flag, rg would instead search all
      # files and find "World" (or error on an unknown flag) — either of which
      # this assertion now catches.
      assert {:ok, output} =
               FileGrep.execute(ctx, %{
                 "pattern" => "World",
                 "path" => root,
                 "glob" => "--debug"
               })

      assert output =~ "No matches"
      refute output =~ "World"
    end
  end
end
