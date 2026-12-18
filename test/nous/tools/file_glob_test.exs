defmodule Nous.Tools.FileGlobTest do
  use ExUnit.Case, async: true

  alias Nous.Tools.FileGlob

  @moduletag :tmp_dir

  defp ctx(root), do: Nous.RunContext.new(%{workspace_root: root})

  defp setup_workspace_with_outside(tmp_dir) do
    workspace = Path.join(tmp_dir, "workspace")
    outside = Path.join(tmp_dir, "outside")
    File.mkdir_p!(workspace)
    File.mkdir_p!(outside)

    File.write!(Path.join(workspace, "in_workspace.txt"), "safe\n")
    File.write!(Path.join(outside, "secret.txt"), "TOP_SECRET\n")

    %{workspace: workspace, outside: outside}
  end

  describe "normal globbing" do
    test "matches files by wildcard and excludes directories and dotfiles", %{tmp_dir: root} do
      File.mkdir_p!(Path.join(root, "lib/nested"))
      File.write!(Path.join(root, "lib/app.ex"), "defmodule App, do: :ok\n")
      File.write!(Path.join(root, "lib/nested/worker.ex"), "defmodule Worker, do: :ok\n")
      File.write!(Path.join(root, "README.md"), "# readme\n")
      File.write!(Path.join(root, ".hidden.ex"), "secret\n")

      assert {:ok, output} =
               FileGlob.execute(ctx(root), %{"pattern" => "**/*.ex", "path" => root})

      files = output |> String.split("\n") |> Enum.map(&Path.relative_to(&1, root)) |> Enum.sort()
      assert files == ["lib/app.ex", "lib/nested/worker.ex"]
      refute output =~ ".hidden.ex"
    end

    test "resolves a relative base path within the workspace", %{tmp_dir: root} do
      File.mkdir_p!(Path.join(root, "sub"))
      File.write!(Path.join(root, "top.txt"), "top\n")
      File.write!(Path.join(root, "sub/inner.txt"), "inner\n")

      assert {:ok, output} = FileGlob.execute(ctx(root), %{"pattern" => "*.txt", "path" => "sub"})

      assert output =~ "inner.txt"
      refute output =~ "top.txt"
    end

    test "returns a no-matches message when nothing matches", %{tmp_dir: root} do
      File.write!(Path.join(root, "only.txt"), "hello\n")

      assert {:ok, "No files matched pattern: *.rb"} =
               FileGlob.execute(ctx(root), %{"pattern" => "*.rb", "path" => root})
    end

    test "defaults omitted path to workspace root", %{tmp_dir: root} do
      File.write!(Path.join(root, "root_only.txt"), "ok\n")

      assert {:ok, output} = FileGlob.execute(ctx(root), %{"pattern" => "*.txt"})
      assert output =~ "root_only.txt"
    end

    test "caps returned matches at the 200-file default limit", %{tmp_dir: root} do
      for i <- 1..205 do
        File.write!(
          Path.join(root, "file_#{String.pad_leading(Integer.to_string(i), 3, "0")}.txt"),
          "x"
        )
      end

      assert {:ok, output} = FileGlob.execute(ctx(root), %{"pattern" => "*.txt", "path" => root})
      lines = String.split(output, "\n", trim: true)
      assert length(lines) == 200
    end
  end

  describe "PathGuard workspace confinement" do
    test "excludes a symlink inside the workspace pointing to a file outside", %{tmp_dir: tmp_dir} do
      %{workspace: workspace, outside: outside} = setup_workspace_with_outside(tmp_dir)
      secret = Path.join(outside, "secret.txt")
      File.ln_s!(secret, Path.join(workspace, "leak.txt"))

      assert {:ok, output} =
               FileGlob.execute(ctx(workspace), %{"pattern" => "**/*.txt", "path" => workspace})

      assert output =~ "in_workspace.txt"
      refute output =~ "leak.txt"
      refute output =~ "secret.txt"

      assert {:ok, "No files matched pattern: leak.txt"} =
               FileGlob.execute(ctx(workspace), %{"pattern" => "leak.txt", "path" => workspace})
    end

    test "excludes files reached through a symlinked directory pointing outside", %{
      tmp_dir: tmp_dir
    } do
      %{workspace: workspace, outside: outside} = setup_workspace_with_outside(tmp_dir)
      File.ln_s!(outside, Path.join(workspace, "escape_dir"))

      assert {:ok, "No files matched pattern: escape_dir/*.txt"} =
               FileGlob.execute(ctx(workspace), %{
                 "pattern" => "escape_dir/*.txt",
                 "path" => workspace
               })

      assert {:ok, output} =
               FileGlob.execute(ctx(workspace), %{"pattern" => "**/*.txt", "path" => workspace})

      assert output =~ "in_workspace.txt"
      refute output =~ "secret.txt"
    end

    test "rejects ../ relative traversal in path", %{tmp_dir: tmp_dir} do
      %{workspace: workspace} = setup_workspace_with_outside(tmp_dir)

      assert {:error, reason} =
               FileGlob.execute(ctx(workspace), %{"pattern" => "*.txt", "path" => "../outside"})

      assert reason =~ "escapes the workspace root"
    end

    test "rejects traversal segments in patterns before globbing", %{tmp_dir: tmp_dir} do
      %{workspace: workspace} = setup_workspace_with_outside(tmp_dir)

      for pattern <- ["../outside/*.txt", "**/../*.txt", "sub/../*.txt", ~S(\.\./*.txt)] do
        assert {:error, reason} = FileGlob.execute(ctx(workspace), %{"pattern" => pattern})
        assert reason =~ "workspace root"
      end
    end

    test "absolute patterns must start inside the workspace", %{tmp_dir: tmp_dir} do
      %{workspace: workspace, outside: outside} = setup_workspace_with_outside(tmp_dir)

      assert {:error, reason} =
               FileGlob.execute(ctx(workspace), %{"pattern" => Path.join(outside, "*.txt")})

      assert reason =~ "escapes the workspace root"

      assert {:ok, output} =
               FileGlob.execute(ctx(workspace), %{"pattern" => Path.join(workspace, "*.txt")})

      assert Path.basename(output) == "in_workspace.txt"
    end

    test "rejects an absolute path outside the workspace", %{tmp_dir: tmp_dir} do
      %{workspace: workspace, outside: outside} = setup_workspace_with_outside(tmp_dir)

      assert {:error, reason} =
               FileGlob.execute(ctx(workspace), %{"pattern" => "*.txt", "path" => outside})

      assert reason =~ "escapes the workspace root"
    end
  end
end
