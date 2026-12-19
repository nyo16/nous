defmodule Nous.EventSink.Envelope do
  @moduledoc false

  @names Map.new(Nous.Eval.Telemetry.all_events(), &{&1, Enum.join(&1, ".")})
  @ids ~w(trace_id agent_run_id parent_agent_run_id tool_call_id parent_tool_call_id sim_trace_id)a

  # Keep the telemetry units. In particular, duration and time_to_first_token
  # are native time, not the wall-clock microseconds of the envelope.
  @measurements ~w(
    system_time monotonic_time duration time_to_first_token timeout
    total_tokens input_tokens output_tokens cache_creation_input_tokens cache_read_input_tokens
    tool_calls requests iterations retries_left keys_updated count chunk_count strategies dropped
    chain_length bytes_before bytes_after turns agent_iterations simulator_tokens
    seen_roots sampled captured dropped_admission dropped_queue dropped_store lost filter_error
    session_key_missing redaction_failed scored score_failed skipped_budget abandoned stored
    cost spent max_cost
  )a
  @numbers ~w(
    tool_count sub_agent_index iteration max_iterations tool_calls attempt max_retries message_count
    turn confidence threshold messages_before messages_after question_count node_count nodes_executed
    window_ms
  )a
  @flags ~w(
    has_tools fallback_used needs_response stream result_modified has_tool_calls has_timeout success
    will_retry canary_failed fail_closed llm_called summarized sent
  )a
  @labels ~w(
    agent_name model_provider model_name active_model_provider active_model_name sub_agent_template
    provider original_provider original_model active_provider active_model failed_provider failed_model
    next_provider next_model router tier tool_module hook_name backend model strategy skill_name group
    workflow_id workflow_name node_id sim_model template_version instance rule scorer
  )a
  @categories ~w(
    role kind outcome approval callback_type granularity event hook_type verdict surface severity
    aggregation action activation_type mode status node_type source case_kind termination end_state_status
  )a

  @spec telemetry([atom()], term(), term()) :: Nous.EventSink.event()
  def telemetry(name, measurements, metadata) do
    %{
      version: 1,
      name: Map.fetch!(@names, name),
      timestamp_us: System.system_time(:microsecond),
      metadata: metadata(name, metadata),
      measurements: select(%{}, measurements, @measurements, &number/1)
    }
  end

  @spec correlation(map() | nil) :: map()
  def correlation(scope), do: select(%{}, scope, @ids, &identifier/1)

  defp metadata(name, data) when is_map(data) do
    data
    |> correlation()
    |> select(data, @numbers, &number/1)
    |> select(data, @flags, &flag/1)
    |> select(data, @labels, &label/1)
    |> select(data, @categories, &category/1)
    |> event_labels(name, data)
  end

  defp metadata(_name, _data), do: %{}

  @finish_reasons ~w(
    stop length tool_calls function_call content_filter end_turn max_tokens tool_use
  )

  # The executor knows the registered tool. An agent tool_call may instead
  # name an arbitrary string invented by the model.
  defp event_labels(acc, [:nous, :tool | _], data),
    do: select(acc, data, [:tool_name], &label/1)

  defp event_labels(acc, [:nous, :agent, :model, :stop], %{finish_reason: reason}) do
    case label(reason) do
      value when value in @finish_reasons -> Map.put(acc, :finish_reason, value)
      _ -> acc
    end
  end

  defp event_labels(acc, [:nous, :eval, :online, :dropped], %{reason: reason})
       when reason in [:admission, :queue, :store, :lost],
       do: Map.put(acc, :reason, Atom.to_string(reason))

  defp event_labels(acc, _name, _data), do: acc

  # Iterate the fixed allowlist, never the caller's potentially unbounded map.
  defp select(acc, data, keys, normalize) when is_map(data) do
    Enum.reduce(keys, acc, fn key, fields ->
      with %{^key => value} <- data,
           normalized when not is_nil(normalized) <- normalize.(value) do
        Map.put(fields, key, normalized)
      else
        _ -> fields
      end
    end)
  end

  defp select(acc, _data, _keys, _normalize), do: acc

  @int64 -0x8000000000000000..0x7FFFFFFFFFFFFFFF
  defp number(value) when is_float(value) or value in @int64, do: value
  defp number(_), do: nil

  defp flag(value) when is_boolean(value), do: value
  defp flag(_), do: nil

  defp category(value) when is_atom(value) and value not in [nil, true, false],
    do: identifier(Atom.to_string(value))

  defp category(_), do: nil

  defp label(value) when is_atom(value), do: category(value)
  defp label(value), do: identifier(value)

  defp identifier(value) when is_binary(value) and byte_size(value) in 1..128 do
    if Regex.match?(~r/\A[A-Za-z0-9_.:\/+-]+\z/, value) do
      # A tiny label may be a slice of an entire provider response.
      if :binary.referenced_byte_size(value) > byte_size(value),
        do: :binary.copy(value),
        else: value
    end
  end

  defp identifier(_), do: nil
end
