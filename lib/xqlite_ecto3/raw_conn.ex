defmodule XqliteEcto3.RawConn do
  @moduledoc false

  defstruct []

  defimpl DBConnection.Query do
    def parse(query, _opts), do: query
    def describe(query, _opts), do: query
    def encode(_query, _params, _opts), do: []
    def decode(_query, result, _opts), do: result
  end

  defimpl String.Chars do
    def to_string(_query), do: "#raw-conn-handle"
  end
end
