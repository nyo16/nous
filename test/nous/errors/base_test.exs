defmodule Nous.Errors.BaseTest do
  use ExUnit.Case, async: true

  defmodule LookupError do
    use Nous.Errors.Base, fields: [:key, :scope]

    defp default_message(%{key: key, scope: scope}), do: "Missing #{key} in #{scope || "root"}"
  end

  test "default messages receive every declared field, including omitted ones" do
    error = LookupError.exception(key: "color")
    assert Exception.message(error) == "Missing color in root"
    assert %LookupError{key: "color", scope: nil} = error
  end

  test "message overrides preserve details and bare messages are valid exceptions" do
    error = LookupError.exception(message: "Unknown shade", key: "red", scope: :palette)
    assert %LookupError{key: "red", scope: :palette} = error
    assert Exception.message(error) == "Unknown shade"
    assert_raise LookupError, "Missing setting", fn -> raise LookupError, "Missing setting" end
  end
end
