defmodule Nous.HTTP.BackendResolutionTest do
  # Both backend families resolve global environment variables and application config.
  use ExUnit.Case, async: false

  alias Nous.HTTP.{Backend, StreamBackend}
  alias Nous.Providers.HTTP

  defmodule CustomBackend do
    @behaviour Nous.HTTP.Backend
    @impl true
    def post(_url, _body, _headers, _opts), do: {:ok, %{"who" => "custom"}}
  end

  defmodule CustomStreamBackend do
    @behaviour Nous.HTTP.StreamBackend
    @impl true
    def stream(_url, _body, _headers, _opts) do
      {:ok, [%{"who" => "custom"}, {:stream_done, "stop"}]}
    end
  end

  setup %{env: env, config: config} do
    prev_env = System.get_env(env)
    prev_app = Application.fetch_env(:nous, config)

    on_exit(fn ->
      if prev_env, do: System.put_env(env, prev_env), else: System.delete_env(env)

      case prev_app do
        :error -> Application.delete_env(:nous, config)
        {:ok, value} -> Application.put_env(:nous, config, value)
      end
    end)

    bypass = Bypass.open()
    %{bypass: bypass, url: "http://localhost:#{bypass.port}/v1/x"}
  end

  for {option, env, config, req, hackney, custom} <- [
        {:backend, "NOUS_HTTP_BACKEND", :http_backend, Backend.Req, Backend.Hackney,
         CustomBackend},
        {:stream_backend, "NOUS_HTTP_STREAM_BACKEND", :http_stream_backend, StreamBackend.Req,
         StreamBackend.Hackney, CustomStreamBackend}
      ] do
    describe "#{option} resolution" do
      @describetag option: option,
                   env: env,
                   config: config,
                   req: req,
                   hackney: hackney,
                   custom: custom

      test "per-call option overrides the environment and application config", ctx do
        Application.put_env(:nous, ctx.config, ctx.req)
        System.put_env(ctx.env, "req")

        assert_custom_backend(ctx, [{ctx.option, ctx.custom}])
      end

      test "req in the environment overrides Hackney in application config", ctx do
        Application.put_env(:nous, ctx.config, ctx.hackney)
        System.put_env(ctx.env, "req")

        assert_http_backend(ctx, "req/")
      end

      test "hackney in the environment overrides Req in application config", ctx do
        Application.put_env(:nous, ctx.config, ctx.req)
        System.put_env(ctx.env, "hackney")

        assert_http_backend(ctx, "hackney")
      end

      test "application config overrides the default when the environment is unset", ctx do
        System.delete_env(ctx.env)
        Application.put_env(:nous, ctx.config, ctx.hackney)

        assert_http_backend(ctx, "hackney")
      end

      test "defaults to Req when nothing is configured", ctx do
        System.delete_env(ctx.env)
        Application.delete_env(:nous, ctx.config)

        assert_http_backend(ctx, "req/")
      end

      test "a fully qualified module name selects a custom backend", ctx do
        System.put_env(ctx.env, inspect(ctx.custom))

        assert_custom_backend(ctx, [])
      end

      test "an unknown module name falls back to application config", ctx do
        Application.put_env(:nous, ctx.config, ctx.hackney)
        System.put_env(ctx.env, "Definitely.Not.A.Real.Module.#{System.unique_integer()}")

        assert_http_backend(ctx, "hackney")
      end

      test "a module without the required callback falls back to application config", ctx do
        Application.put_env(:nous, ctx.config, ctx.hackney)
        System.put_env(ctx.env, "Enum")

        assert_http_backend(ctx, "hackney")
      end
    end
  end

  defp assert_custom_backend(%{option: :backend, url: url}, opts) do
    assert {:ok, %{"who" => "custom"}} = HTTP.post(url, %{}, [], opts)
  end

  defp assert_custom_backend(%{option: :stream_backend, url: url}, opts) do
    assert {:ok, stream} = HTTP.stream(url, %{}, [], opts)
    assert Enum.to_list(stream) == [%{"who" => "custom"}, {:stream_done, "stop"}]
  end

  defp assert_http_backend(%{option: option, bypass: bypass, url: url}, client) do
    Bypass.expect_once(bypass, "POST", "/v1/x", fn conn ->
      agent = conn |> Plug.Conn.get_req_header("user-agent") |> List.first("")
      assert String.downcase(agent) =~ client

      case option do
        :backend ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.resp(200, ~s({"text":"hi"}))

        :stream_backend ->
          conn
          |> Plug.Conn.put_resp_content_type("text/event-stream")
          |> Plug.Conn.resp(200, "data: {\"text\":\"hi\"}\n\ndata: [DONE]\n\n")
      end
    end)

    case option do
      :backend ->
        assert {:ok, %{"text" => "hi"}} = HTTP.post(url, %{}, [])

      :stream_backend ->
        assert {:ok, stream} = HTTP.stream(url, %{}, [])
        assert Enum.to_list(stream) == [%{"text" => "hi"}, {:stream_done, "stop"}]
    end
  end
end
