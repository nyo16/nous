defmodule Nous.MCP.Connection do
  @moduledoc """
  Resolves an authorized MCP client for the current run.

  Implement `connect/1` in the host application. Read the authenticated
  identity from `ctx.principal` for a user-scoped client, or return an
  application-owned service client. The host supervises clients and manages
  credentials, consent and refresh. Nous calls this callback during discovery
  and again immediately before every invocation.
  """

  @type error :: :unauthenticated | :authorization_required | :forbidden | :unavailable
  @type client :: {module(), term()}

  @callback connect(Nous.RunContext.t()) :: {:ok, client()} | {:error, error()}
end
