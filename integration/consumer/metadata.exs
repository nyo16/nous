# Executed in the directory containing unpacked, unpublished releases.
metadata =
  Map.new(System.argv(), fn app ->
    {:ok, entries} = :file.consult(~c"#{app}.config")
    {app, Map.new(entries)}
  end)

for {app, package} <- metadata do
  ^app = package["name"]
  true = package["version"] == metadata["nous"]["version"]

  for file <- package["files"] do
    if String.starts_with?(file, ["test/", "packages/", "examples/", "priv/plts/"]) do
      raise "#{app} unexpectedly ships #{file}"
    end
  end

  requires =
    Map.new(package["requirements"], fn dep ->
      dep = Map.new(dep)
      {dep["name"], dep["requirement"]}
    end)

  expected =
    case app do
      "nous" -> []
      "nous_eval_" <> _ -> ["nous_eval"]
      _ -> ["nous"]
    end

  ^expected = Map.keys(Map.take(requires, Map.keys(metadata)))

  for dep <- expected do
    true = Version.match?(metadata[dep]["version"], requires[dep])
    false = Version.match?("0.22.0", requires[dep])
  end

  if app in ["nous", "nous_eval"] do
    [] = Map.keys(Map.take(requires, ["exqlite", "duckdbex"]))
  end
end
