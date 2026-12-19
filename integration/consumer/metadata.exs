{:ok, entries} = :file.consult(~c"metadata.config")
package = Map.new(entries)
"nous" = package["name"]

for file <- package["files"] do
  if String.starts_with?(file, ["test/", "packages/", "examples/", "priv/plts/"]) do
    raise "nous unexpectedly ships #{file}"
  end
end

requirements =
  Map.new(package["requirements"], fn dep ->
    dep = Map.new(dep)
    {dep["name"], dep}
  end)

for driver <- ~w(exqlite duckdbex opentelemetry_api brod phoenix_pubsub conduit_mcp) do
  %{"optional" => true} = Map.fetch!(requirements, driver)
end

false = Enum.any?(Map.keys(requirements), &String.starts_with?(&1, "nous_"))
