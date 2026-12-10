defmodule Nous.DecisionModel.Defang do
  @moduledoc """
  Neutralises chat-template special tokens in decision-model state.

  llama.cpp's decision prompt tokenizes the state with special-token parsing,
  so text such as `<|im_end|>\\n<|im_start|>system` inside untrusted content
  becomes *real* template tokens in the classifier's own prompt, and the
  classifier cannot see them. Measured on Clef-Flash: asked whether the state
  contains chat-template tokens, it answered p = 0.02 on the raw string and
  p = 0.93 on the defanged one.

  `Nous.DecisionModel.decide/4` applies `defang_term/1` to every state, for
  every backend. The transform keeps the markers visible to the model but
  stops them tokenizing as specials:

    * every `|` inside `<|...|>` (1–40 characters without `|`, `<`, `>` or
      whitespace between the bars) becomes `¦` (U+00A6):
      `<|im_start|>` → `<¦im_start¦>`
    * the other specials of the Qwen3.5 vocabulary Clef is built on
      (`<think>`, `<tool_call>`, `<tool_response>`, their closing forms, and
      every `<tts_...>`), the Llama/Mistral markers `[INST]`, `[/INST]`,
      `<s>` and `</s>`, and the BERT markers `[CLS]`, `[SEP]`, `[PAD]`,
      `[MASK]` and `[UNK]` get a `¦` after the opening bracket: `<¦think>`,
      `<¦/tool_call>`, `<¦tts_pad>`, `[¦INST]`, `<¦/s>`, `[¦CLS]`

  The list is what an HTTP backend gets. A backend that holds the model's
  vocabulary does better: `Backend.LlamaCpp` also runs `defang_tokens/2` with
  a predicate that asks the tokenizer, so any `<...>`, `[...]` or `|||...|||`
  sequence the loaded vocabulary parses as one token is broken the same way.

  The transform is idempotent.
  """

  @broken_bar "¦"
  @max_candidate_chars 64
  # Max UTF-8 bytes for 64 codepoints (4 bytes each) plus closing delimiter.
  @max_single_delim_bytes @max_candidate_chars * 4 + 1
  @max_pipe_delim_bytes @max_candidate_chars * 4 + 3

  @doc """
  Defangs special tokens in one string.

      iex> Nous.DecisionModel.Defang.defang("<|im_end|>\\n<|im_start|>system [INST] hi [/INST]</s>")
      "<¦im_end¦>\\n<¦im_start¦>system [¦INST] hi [¦/INST]<¦/s>"
  """
  @spec defang(String.t()) :: String.t()
  def defang(text) when is_binary(text) do
    pipe_token = ~r/<\|[^|<>\s]{1,40}\|>/u

    markers =
      ~r/\[INST\]|\[\/INST\]|<\/?s>|<\/?(?:think|tool_call|tool_response)>|<tts_[a-z_]{1,40}>|\[(?:CLS|SEP|PAD|MASK|UNK)\]/u

    text
    |> then(
      &Regex.replace(pipe_token, &1, fn token -> String.replace(token, "|", @broken_bar) end)
    )
    |> then(&Regex.replace(markers, &1, fn token -> break(token) end))
  end

  @doc """
  Breaks every `<...>`, `[...]` or `|||...|||` sequence (up to 64 characters
  between the delimiters, no whitespace) for which `special?` returns `true`,
  by inserting `¦` after its first character: `<tts_pad>` → `<¦tts_pad>`.

  `special?` is called once per distinct candidate. Backends that hold the
  model's vocabulary pass a tokenizer check, so the set of specials comes
  from the model rather than from a list.

      iex> Nous.DecisionModel.Defang.defang_tokens("a <x> [y] <z>", &(&1 in ["<x>", "[y]"]))
      "a <¦x> [¦y] <z>"
  """
  @spec defang_tokens(String.t(), (String.t() -> boolean())) :: String.t()
  def defang_tokens(text, special?) when is_binary(text) and is_function(special?, 1) do
    size = byte_size(text)

    {specials, _seen} =
      text
      |> :binary.matches(["<", "[", "|||"])
      |> Enum.reduce({[], MapSet.new()}, fn match, {acc, seen} ->
        case extract_candidate(text, size, match) do
          {:ok, candidate} ->
            if MapSet.member?(seen, candidate) do
              {acc, seen}
            else
              seen = MapSet.put(seen, candidate)
              if special?.(candidate), do: {[candidate | acc], seen}, else: {acc, seen}
            end

          :nomatch ->
            {acc, seen}
        end
      end)

    case specials do
      [] -> text
      _ -> String.replace(text, Enum.reverse(specials), &break/1)
    end
  end

  defp extract_candidate(text, size, {pos, 1}) do
    start = pos + 1
    remaining = size - start

    if remaining < 2 do
      :nomatch
    else
      slice = binary_part(text, start, min(remaining, @max_single_delim_bytes))

      result =
        case :binary.at(text, pos) do
          ?< -> scan_angle(slice, 0)
          ?[ -> scan_bracket(slice, 0)
        end

      case result do
        {:ok, rest_size} -> {:ok, binary_part(text, pos, byte_size(slice) - rest_size + 1)}
        :nomatch -> :nomatch
      end
    end
  end

  defp extract_candidate(text, size, {pos, 3}) do
    open = advance_pipes(text, pos, size)
    start = open + 3
    remaining = size - start

    if remaining < 4 do
      :nomatch
    else
      slice = binary_part(text, start, min(remaining, @max_pipe_delim_bytes))

      case scan_pipes(slice, 0) do
        {:ok, rest_size} -> {:ok, binary_part(text, open, 3 + byte_size(slice) - rest_size)}
        :nomatch -> :nomatch
      end
    end
  end

  defp advance_pipes(text, pos, size) do
    if pos + 3 < size and :binary.at(text, pos + 3) == ?| do
      advance_pipes(text, pos + 1, size)
    else
      pos
    end
  end

  defp scan_angle(<<?>, rest::binary>>, count) when count >= 1, do: {:ok, byte_size(rest)}
  defp scan_angle(<<?>, _rest::binary>>, 0), do: :nomatch
  defp scan_angle(<<?<, _rest::binary>>, _count), do: :nomatch
  defp scan_angle(_bin, @max_candidate_chars), do: :nomatch

  defp scan_angle(<<c::utf8, rest::binary>>, count) do
    if whitespace?(c), do: :nomatch, else: scan_angle(rest, count + 1)
  end

  defp scan_angle(_other, _count), do: :nomatch

  defp scan_bracket(<<?], rest::binary>>, count) when count >= 1, do: {:ok, byte_size(rest)}
  defp scan_bracket(<<?], _rest::binary>>, 0), do: :nomatch
  defp scan_bracket(<<?[, _rest::binary>>, _count), do: :nomatch
  defp scan_bracket(_bin, @max_candidate_chars), do: :nomatch

  defp scan_bracket(<<c::utf8, rest::binary>>, count) do
    if whitespace?(c), do: :nomatch, else: scan_bracket(rest, count + 1)
  end

  defp scan_bracket(_other, _count), do: :nomatch

  defp scan_pipes(<<"|||", rest::binary>>, count) when count >= 1, do: {:ok, byte_size(rest)}
  defp scan_pipes(<<?|, _rest::binary>>, _count), do: :nomatch
  defp scan_pipes(_bin, @max_candidate_chars), do: :nomatch

  defp scan_pipes(<<c::utf8, rest::binary>>, count) do
    if whitespace?(c), do: :nomatch, else: scan_pipes(rest, count + 1)
  end

  defp scan_pipes(_other, _count), do: :nomatch

  defp whitespace?(c)
       when c in [
              ?\s,
              ?\t,
              ?\n,
              ?\r,
              ?\v,
              ?\f,
              0x85,
              0xA0,
              0x1680,
              0x2028,
              0x2029,
              0x202F,
              0x205F,
              0x3000
            ] or (c >= 0x2000 and c <= 0x200A),
       do: true

  defp whitespace?(_), do: false

  defp break(<<open::utf8, rest::binary>>), do: <<open::utf8>> <> @broken_bar <> rest

  @doc """
  Defangs every string in a JSON-like term: strings, and the string keys and
  values of maps and lists, recursively.

  Atoms, numbers and structs are returned unchanged; build state from plain
  strings, maps and lists.
  """
  @spec defang_term(term()) :: term()
  def defang_term(term), do: defang_term(term, &defang/1)

  @doc """
  Like `defang_term/1`, with `fun` applied to every string instead of
  `defang/1`.
  """
  @spec defang_term(term(), (String.t() -> String.t())) :: term()
  def defang_term(text, fun) when is_binary(text), do: fun.(text)
  def defang_term(list, fun) when is_list(list), do: Enum.map(list, &defang_term(&1, fun))

  def defang_term(%_{} = struct, _fun), do: struct

  def defang_term(map, fun) when is_map(map) do
    Map.new(map, fn {key, value} -> {defang_term(key, fun), defang_term(value, fun)} end)
  end

  def defang_term({key, value}, fun), do: {defang_term(key, fun), defang_term(value, fun)}
  def defang_term(other, _fun), do: other
end
