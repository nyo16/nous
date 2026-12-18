defmodule Nous.StoreFile do
  @moduledoc """
  Secure file creation for database adapters. `open/3` passes existing
  databases through unchanged and publishes a new database with mode 0600.
  The open callback must return `{:ok, handle}` or `{:error, reason}`; close
  must flush the staged database and return `:ok` before publication.
  """

  # Neither driver takes a creation mode, and DuckDB rejects an empty file.
  # Initialize in a private directory, close the driver, then publish the
  # owner-only file without replacing a concurrently created database.
  def open(path, open, _close) when path in [":memory:", ""], do: open.(path)

  def open(path, open, close) do
    case File.stat(path) do
      {:ok, _} -> open.(path)
      {:error, :enoent} -> create(path, open, close)
      {:error, _} = error -> error
    end
  end

  defp create(path, open, close) do
    parent = Path.dirname(path)
    dir = Path.join(parent, ".nous-" <> Base.url_encode64(:crypto.strong_rand_bytes(16)))
    staged = Path.join(dir, "db")

    with :ok <- ensure_dir(parent), :ok <- File.mkdir(dir) do
      result =
        try do
          with :ok <- File.chmod(dir, 0o700),
               {:ok, db} <- open.(staged),
               :ok <- close.(db),
               :ok <- File.chmod(staged, 0o600) do
            publish(staged, path)
          end
        after
          File.rm(staged)
          File.rmdir(dir)
        end

      with :ok <- result, do: open.(path)
    end
  end

  defp publish(staged, path) do
    case File.ln(staged, path) do
      {:error, :eexist} -> with {:ok, _} <- File.stat(path), do: :ok
      result -> result
    end
  end

  defp ensure_dir(path) do
    case File.stat(path) do
      {:ok, %{type: :directory}} ->
        :ok

      {:ok, _} ->
        {:error, :enotdir}

      {:error, :enoent} ->
        with :ok <- ensure_dir(Path.dirname(path)) do
          case File.mkdir(path) do
            :ok -> File.chmod(path, 0o700)
            {:error, :eexist} -> with {:ok, _} <- File.stat(path), do: :ok
            {:error, _} = error -> error
          end
        end

      {:error, _} = error ->
        error
    end
  end
end
