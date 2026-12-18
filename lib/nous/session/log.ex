defmodule Nous.Session.Log do
  @moduledoc """
  An append-only event log with a model-visible surface derived by folding.

  The log is the source of truth. `derive_messages/1` projects it into the
  `[%Nous.Message{}]` list every existing caller already reads, so the log can be
  internal while `result.messages` stays byte-identical (plan constraint D2).

  ## Replace, don't delete

      {:ok, log} = Log.append(log, :assistant_message, %{content: "…"})
      {:ok, log} = Log.append(log, :system_message, %{
        content: "[summary of 1-40]",
        surface_op: {:replace, 1, 40}
      })

  After that append, `derive_messages/1` shows the summary in place of events 1
  through 40, while `events/1` still returns all of them. Compaction stops
  destroying history — which is the whole point, and what makes fork, rewind and
  audit possible later.

  ## Cost

  Folding on every read would make the O(n) append this replaced look cheap. The
  fold is memoized against `replace_generation` — a counter bumped only by a
  replace — plus the event count, so an ordinary append extends the cached list
  instead of rebuilding it, and a replace invalidates it exactly once.

  ## Bounding the log: `snapshot/1`

  A replace shadows events; it does not remove them, so a long-running session
  that is summarised again and again keeps every original event plus every
  superseded summary, and its persisted blob grows with the number of
  compactions. `snapshot/1` drops every shadowed event and keeps the rest with
  their seqs intact, so the log becomes O(live history). It is a deliberate,
  explicit trade: after a snapshot the shadowed history is gone from this log,
  so fork/rewind past that point is no longer possible. Nothing calls it
  implicitly; `Nous.Plugins.Summarization` does so only with
  `snapshot_log: true`.

  ## What is *not* in the log

  The system prompt **rewrite** performed per request by
  `Nous.AgentRunner.PromptAssembly` is assembly-time state, not history: it is
  derived from agent config, plugins and skills at request time, it is replaced
  wholesale on every request, and logging each rewrite would append N copies of
  the same text to a durable log. System messages that are genuinely part of the
  transcript — the initial one, and the summary
  `Nous.Plugins.Summarization` appends — are `:system_message` events like any
  other. See `Nous.Session.Event`.
  """

  alias Nous.Message
  alias Nous.Session.Event

  require Logger

  @typedoc """
  `events` is kept newest-first so an append is O(1); `events/1` reverses.

  `cache` holds the generation, event count and indexed projection. Pending
  appends are kept newest first until the next materialization.
  """
  @type t :: %__MODULE__{
          events: [Event.t()],
          next_seq: non_neg_integer(),
          replace_generation: non_neg_integer(),
          cache: {non_neg_integer(), non_neg_integer(), {indexed(), indexed()}} | nil
        }
  @typep indexed :: [{non_neg_integer(), Message.t()}]

  defstruct events: [], next_seq: 0, replace_generation: 0, cache: nil

  @doc """
  An empty log.
  """
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc """
  Append an event.

  `seq` is assigned here and is always contiguous — it equals the event's index,
  which is what lets `{:replace, start, stop}` name a range without storing
  pointers.

  Returns `{:error, reason}` on an invalid event; a bad event must never take down
  a live run.

  `time` defaults to now. Pass it explicitly when the event records something that
  already happened, which is required in two places: appending an existing
  `%Nous.Message{}` must reproduce that message's own `created_at` (the fold
  stamps from the event time, so re-stamping would make `add_message/2` lossy),
  and rebuilding a log from persisted events must keep their original times rather
  than the moment of the restore.

  ## Examples

      iex> log = Nous.Session.Log.new()
      iex> {:ok, log} = Nous.Session.Log.append(log, :user_message, %{content: "hi"})
      iex> {:ok, log} = Nous.Session.Log.append(log, :assistant_message, %{content: "hello"})
      iex> Enum.map(Nous.Session.Log.events(log), & &1.seq)
      [0, 1]

  """
  @spec append(t(), Event.type(), map(), DateTime.t() | nil) :: {:ok, t()} | {:error, term()}
  def append(%__MODULE__{} = log, type, data, time \\ nil) when is_map(data) do
    case Event.new(log.next_seq, type, data, time) do
      {:ok, event} -> {:ok, put_event(log, event)}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Append an event, logging and returning the log unchanged on failure.

  For call sites inside the agent loop, where losing one bookkeeping event is
  strictly better than failing the user's run. The failure is never silent.
  """
  @spec append!(t(), Event.type(), map(), DateTime.t() | nil) :: t()
  def append!(%__MODULE__{} = log, type, data, time \\ nil) do
    case append(log, type, data, time) do
      {:ok, log} ->
        log

      {:error, reason} ->
        Logger.warning(
          "Nous.Session.Log: dropping invalid #{inspect(type)} event (#{inspect(reason)}). " <>
            "The run continues, but this session's log is now incomplete."
        )

        log
    end
  end

  @doc """
  Every event ever appended, oldest first, including shadowed ones.
  """
  @spec events(t()) :: [Event.t()]
  def events(%__MODULE__{events: events}), do: Enum.reverse(events)

  @doc """
  Events from `seq` onward, oldest first. Costs O(number returned), not O(log).

  `events/1` reverses the whole list, which is fine for a one-off read and wrong
  for anything on the append path — publishing newly committed events runs on
  every append, and so does a consumer catching up from a known seq. Because
  events are stored newest-first, walking while `event.seq >= seq` touches only
  what is new — and, unlike counting, stays correct after a `snapshot/1` has
  left gaps in the seq sequence.

  `seq` at or beyond the end returns `[]`.

  ## Examples

      iex> log = Nous.Session.Log.new()
      iex> {:ok, log} = Nous.Session.Log.append(log, :user_message, %{content: "a"})
      iex> {:ok, log} = Nous.Session.Log.append(log, :user_message, %{content: "b"})
      iex> Nous.Session.Log.since(log, 1) |> Enum.map(& &1.data.content)
      ["b"]
      iex> Nous.Session.Log.since(log, 5)
      []

  """
  @spec since(t(), non_neg_integer()) :: [Event.t()]
  def since(%__MODULE__{events: events}, seq) when is_integer(seq) and seq >= 0 do
    events
    |> Enum.take_while(&(&1.seq >= seq))
    |> Enum.reverse()
  end

  @doc """
  Restore an event with the seq it was persisted under.

  `append/4` numbers events itself; this is for rebuilding a log from persisted
  events, where the seqs must survive verbatim — a `{:replace, start, stop}`
  names positions, and after a `snapshot/1` the persisted seqs legitimately
  have gaps. `seq` must be at or past the next seq: restoring behind the head
  would either duplicate a seq or reorder history, and is rejected.
  """
  @spec append_at(t(), non_neg_integer(), Event.type(), map(), DateTime.t() | nil) ::
          {:ok, t()} | {:error, term()}
  def append_at(%__MODULE__{next_seq: next_seq} = log, seq, type, data, time)
      when is_integer(seq) and seq >= next_seq and is_map(data) do
    case Event.new(seq, type, data, time) do
      {:ok, event} -> {:ok, put_event(%{log | next_seq: seq}, event)}
      {:error, reason} -> {:error, reason}
    end
  end

  def append_at(%__MODULE__{next_seq: next_seq}, seq, _type, _data, _time)
      when is_integer(seq) do
    {:error, {:seq_behind_head, seq, next_seq}}
  end

  @doc """
  Drop every shadowed event, keeping the survivors' seqs.

  The surface (`surface/1`, `derive_messages/1`) is unchanged — a shadowed event
  contributes nothing to it by definition — so the memoized fold survives too.
  `count/1` keeps counting from the original head: seqs are never reused.

  ## Examples

      iex> log = Nous.Session.Log.new()
      iex> {:ok, log} = Nous.Session.Log.append(log, :user_message, %{content: "one"})
      iex> {:ok, log} = Nous.Session.Log.append(log, :user_message, %{content: "two"})
      iex> {:ok, log} = Nous.Session.Log.append(log, :system_message, %{content: "[summary]", surface_op: {:replace, 0, 1}})
      iex> log = Nous.Session.Log.snapshot(log)
      iex> Enum.map(Nous.Session.Log.events(log), & &1.seq)
      [2]
      iex> Nous.Session.Log.count(log)
      3

  """
  @spec snapshot(t()) :: t()
  def snapshot(%__MODULE__{replace_generation: 0} = log), do: log

  def snapshot(%__MODULE__{events: events} = log) do
    shadowed = shadowed_seqs_desc(events)
    %{log | events: Enum.reject(events, &MapSet.member?(shadowed, &1.seq))}
  end

  @doc """
  The number of events ever appended — shadowed ones, and ones a `snapshot/1`
  has dropped, included. Equivalently, the next seq.
  """
  @spec count(t()) :: non_neg_integer()
  def count(%__MODULE__{next_seq: next_seq}), do: next_seq

  @doc """
  The surface events, in the order the model sees them: surface-typed events that
  no later replace has shadowed.

  A replacing event takes the position of the range it replaces, **not** its own
  append position. A summary of events 0–40 belongs where those events were; put
  at the end it would read as "here is the conversation, and now a summary of the
  part that came before it", and it would leave a `:tool` message at the head with
  no assistant prelude, which every provider rejects.

  ## Examples

      iex> log = Nous.Session.Log.new()
      iex> {:ok, log} = Nous.Session.Log.append(log, :user_message, %{content: "one"})
      iex> {:ok, log} = Nous.Session.Log.append(log, :step_start, %{})
      iex> {:ok, log} = Nous.Session.Log.append(log, :assistant_message, %{content: "two"})
      iex> Enum.map(Nous.Session.Log.surface(log), & &1.type)
      [:user_message, :assistant_message]

  """
  @spec surface(t()) :: [Event.t()]
  def surface(%__MODULE__{replace_generation: 0} = log) do
    log |> events() |> Enum.filter(&Event.surface?/1)
  end

  def surface(%__MODULE__{events: desc_events}) do
    shadowed = shadowed_seqs_desc(desc_events)

    desc_events
    |> Enum.reduce([], fn event, acc ->
      if Event.surface?(event) and not MapSet.member?(shadowed, event.seq) do
        [event | acc]
      else
        acc
      end
    end)
    |> Enum.sort_by(&position/1)
  end

  @doc """
  Where `event` sits in the surface order: its own seq for an appended event,
  the start of the range it replaces for a replacing one.

  A boundary expressed as a position splits the surface into what came before
  it and what came after, even when a later replace re-used an earlier slot.
  """
  @spec position(Event.t()) :: non_neg_integer()
  def position(%Event{seq: seq} = event) do
    # `Enum.sort_by/2` in `surface/1` is stable, so events sharing a position
    # (a replace and a later plain append that happens to start there) keep
    # their append order.
    case Event.surface_op(event) do
      {:replace, start, _stop} -> start
      :append -> seq
    end
  end

  @doc false
  @spec positions_of(t(), non_neg_integer(), non_neg_integer()) ::
          {non_neg_integer(), non_neg_integer()}
  def positions_of(%__MODULE__{events: events}, first_seq, last_seq)
      when is_integer(first_seq) and is_integer(last_seq) do
    if first_seq == last_seq do
      pos = find_position!(events, first_seq)
      {pos, pos}
    else
      find_two_positions!(events, first_seq, last_seq, nil, nil)
    end
  end

  @doc false
  # Resolve all point edits against one projection. An edit inherits the
  # position and timestamp of its target, so even repeated indices stay valid.
  # The caller supplies the same message-to-event conversion as a single edit.
  @spec replace_messages(
          t(),
          [{integer(), Message.t()}],
          (t(), Message.t(), keyword() -> t())
        ) :: t()
  def replace_messages(%__MODULE__{} = log, replacements, append) do
    indexed = log |> derive_indexed() |> List.to_tuple()

    positions =
      if log.replace_generation == 0 do
        %{}
      else
        for %Event{seq: seq, data: %{surface_op: {:replace, start, _}}} <- log.events,
            into: %{},
            do: {seq, start}
      end

    Enum.reduce(replacements, log, fn {index, message}, acc ->
      if index >= 0 and index < tuple_size(indexed) do
        {seq, original} = elem(indexed, index)
        position = Map.get(positions, seq, seq)

        append.(acc, message,
          surface_op: {:replace, position, position},
          time: original.created_at
        )
      else
        Logger.warning("Nous.Session.Log: replacement index #{index} outside transcript")
        acc
      end
    end)
  end

  @doc """
  The surface messages at or after `position`, and whether a replace appended
  since then swallowed part of them.

  A run that records `count/1` (or the seq of its first event) when it starts
  can ask for "the messages this run appended" afterwards, even if compaction
  rewrote the transcript in the meantime:

    * a replace appended since `position` that stands in for earlier history
      (its range starts before `position`) is not part of the answer — it is a
      summary of messages that came before;
    * if such a replace's range also reaches `position` or past it, part of
      what came after was folded into that summary. The surviving messages are
      returned and the second element is `true`.

  Pruning inside the range (a replace whose range starts at or after
  `position`) is part of the answer like any other message.

  ## Examples

      iex> log = Nous.Session.Log.new()
      iex> {:ok, log} = Nous.Session.Log.append(log, :user_message, %{content: "old"})
      iex> {:ok, log} = Nous.Session.Log.append(log, :assistant_message, %{content: "old answer"})
      iex> start = Nous.Session.Log.count(log)
      iex> {:ok, log} = Nous.Session.Log.append(log, :user_message, %{content: "new"})
      iex> {:ok, log} = Nous.Session.Log.append(log, :assistant_message, %{content: "new answer"})
      iex> {messages, false} = Nous.Session.Log.messages_since(log, start)
      iex> Enum.map(messages, & &1.content)
      ["new", "new answer"]
      iex> {:ok, log} = Nous.Session.Log.append(log, :system_message, %{content: "[summary]", surface_op: {:replace, 0, 2}})
      iex> {messages, true} = Nous.Session.Log.messages_since(log, start)
      iex> Enum.map(messages, & &1.content)
      ["new answer"]

  """
  @spec messages_since(t(), non_neg_integer()) :: {[Message.t()], boolean()}
  def messages_since(%__MODULE__{} = log, position) when is_integer(position) and position >= 0 do
    # Every replace appended since `position` has a seq at or past it; one
    # whose range starts before it speaks for earlier history.
    earlier =
      for event <- since(log, position),
          {:replace, start, stop} <- [Event.surface_op(event)],
          start < position,
          into: %{},
          do: {event.seq, stop}

    # A visible event with a seq at or past `position` is either appended
    # since then (its position is its seq) or a replace; the replaces that
    # stand in for earlier history are dropped here.
    messages =
      for {seq, message} <- derive_indexed(log),
          seq >= position,
          not Map.has_key?(earlier, seq),
          do: message

    {messages, Enum.any?(earlier, fn {_seq, stop} -> stop >= position end)}
  end

  @doc """
  Fold the surface into `{seq, message}` pairs, in the order the model sees them.

  This is the primitive; `derive_messages/1` drops the seqs. Compaction needs the
  pairs: to replace "these messages" it has to name a seq range, and the mapping
  from message position to originating event is exactly what the projection rules
  decide. Re-deriving that mapping outside this module means re-implementing the
  drop rule below, which is how the two would silently diverge.

  Projection rules:

    * `:system_message`, `:user_message`, `:assistant_message` → a message of that
      role, reproduced field for field
    * `:tool_result` → a `:tool` message carrying `tool_call_id` and `name`
    * everything else → nothing

  Nothing else is filtered. An assistant event with neither content nor tool calls
  still projects: it is what happened, and dropping it made
  `Nous.Agent.Context.last_message/1` and output extraction disagree with the log.

  Memoized; see the moduledoc on cost.
  """
  @spec derive_indexed(t()) :: [{non_neg_integer(), Message.t()}]
  def derive_indexed(%__MODULE__{
        cache: {gen, count, {indexed, pending}},
        replace_generation: gen,
        next_seq: count
      }) do
    case pending do
      [] -> indexed
      _ -> indexed ++ Enum.reverse(pending)
    end
  end

  def derive_indexed(%__MODULE__{} = log) do
    log |> surface() |> Enum.flat_map(&project_indexed/1)
  end

  @doc """
  The message list every caller sees: `derive_indexed/1` without the seqs.
  """
  @spec derive_messages(t()) :: [Message.t()]
  def derive_messages(%__MODULE__{} = log) do
    log |> derive_indexed() |> Enum.map(&elem(&1, 1))
  end

  @doc """
  `derive_messages/1`, returning the log with the fold memoized.

  Callers that hold the log (`Nous.Agent.Context`) should use this so a later read
  is free. The cache holds the indexed pairs, so a later `derive_indexed/1` is
  free too.
  """
  @spec materialize(t()) :: {[Message.t()], t()}
  def materialize(%__MODULE__{} = log) do
    indexed = derive_indexed(log)

    {Enum.map(indexed, &elem(&1, 1)),
     %{log | cache: {log.replace_generation, log.next_seq, {indexed, []}}}}
  end

  @doc """
  Seed a log from a flat message list, one surface event per message, in order.

  This is the v1→v2 persistence bridge and what `Nous.run(agent, messages: [...])`
  uses. Messages with an unrecognised role are dropped with a warning rather than
  guessed at.

  Each event takes its message's own `created_at` as its time, so seeding is
  lossless: `seed/1 |> derive_messages/1` returns the input list, timestamps
  included. Re-stamping here would make `Nous.Agent.Context.new(messages: …)`
  quietly rewrite the history it was handed.
  """
  @spec seed([Message.t()]) :: t()
  def seed(messages) when is_list(messages) do
    Enum.reduce(messages, new(), fn message, log ->
      case seed_event(message) do
        {type, data} ->
          append!(log, type, data, Map.get(message, :created_at))

        :skip ->
          Logger.warning(
            "Nous.Session.Log.seed/1: dropping a message with unsupported role " <>
              "#{inspect(Map.get(message, :role))}"
          )

          log
      end
    end)
  end

  # ---------------------------------------------------------------------------

  defp put_event(log, event) do
    generation =
      case Event.surface_op(event) do
        {:replace, _start, _stop} -> log.replace_generation + 1
        :append -> log.replace_generation
      end

    %{
      log
      | events: [event | log.events],
        next_seq: log.next_seq + 1,
        replace_generation: generation,
        cache: extend_cache(log, event, generation)
    }
  end

  # An ordinary append can extend the cached fold in place — that is what keeps
  # the common path off an O(n) rebuild. A replace invalidates it; the next read
  # pays once.
  defp extend_cache(%{cache: {gen, count, {indexed, pending}}} = log, event, generation)
       when gen == generation and count == log.next_seq do
    pending =
      case project_indexed(event) do
        [] -> pending
        [entry] -> [entry | pending]
      end

    {generation, log.next_seq + 1, {indexed, pending}}
  end

  defp extend_cache(_log, _event, _generation), do: nil

  # Shadowing is by **position**, not by raw seq, and that distinction is
  # load-bearing once more than one replace exists.
  #
  # A replace that rewrites a single event in place — pruning an oversized tool
  # result, say — has a HIGH seq but the LOW position of the event it replaced. A
  # later summary covering that region names a *position* range; if shadowing
  # matched raw seqs, the pruning event's own seq would sit outside the range and
  # its message would survive inside the summarized region. That yields an
  # orphaned tool result (its assistant message shadowed, the result not), which
  # every provider rejects, and a stale summary that outlives its own
  # replacement, so compaction would not be repeatable.
  #
  # `seq < replacing.seq` is also how "a replace cannot swallow the future" is
  # stated: an event appended after the replace is never shadowed by it. With no
  # replaces in the log, `position/1` is the identity on seq, so this is a strict
  # generalization of the simpler rule.
  # Walk events once in descending `seq` order while maintaining merged,
  # disjoint, non-adjacent active replacement intervals in a `:gb_trees` keyed
  # by `stop` (value `start`). Every visited replace has `r.seq > current.seq`,
  # so `interval_member?/2` answers whether any later replace shadows `event`
  # in O(log R), giving O((E + R) log R) total time.
  defp shadowed_seqs_desc(desc_events) do
    {shadowed, _intervals} =
      Enum.reduce(desc_events, {MapSet.new(), :gb_trees.empty()}, fn event,
                                                                     {shadowed, intervals} ->
        shadowed =
          if interval_member?(intervals, position(event)),
            do: MapSet.put(shadowed, event.seq),
            else: shadowed

        intervals =
          case Event.surface_op(event) do
            {:replace, start, stop} -> interval_insert(intervals, start, stop)
            :append -> intervals
          end

        {shadowed, intervals}
      end)

    shadowed
  end

  defp interval_member?(intervals, pos) do
    if :gb_trees.is_empty(intervals) do
      false
    else
      case :gb_trees.next(:gb_trees.iterator_from(pos, intervals)) do
        {_stop, start, _next} -> start <= pos
        :none -> false
      end
    end
  end

  defp interval_insert(intervals, new_start, new_stop) do
    iter = :gb_trees.iterator_from(new_start - 1, intervals)
    {to_delete, merged_start, merged_stop} = collect_overlapping(iter, new_start, new_stop, [])

    intervals = Enum.reduce(to_delete, intervals, &:gb_trees.delete/2)
    :gb_trees.enter(merged_stop, merged_start, intervals)
  end

  defp collect_overlapping(iter, merged_start, merged_stop, to_delete) do
    case :gb_trees.next(iter) do
      {stop_i, start_i, next_iter} when start_i <= merged_stop + 1 ->
        collect_overlapping(
          next_iter,
          min(merged_start, start_i),
          max(merged_stop, stop_i),
          [stop_i | to_delete]
        )

      _ ->
        {to_delete, merged_start, merged_stop}
    end
  end

  defp find_position!([%Event{seq: seq} = event | _rest], seq), do: position(event)
  defp find_position!([_ | rest], seq), do: find_position!(rest, seq)
  defp find_position!([], seq), do: raise(KeyError, key: seq, term: %{})

  defp find_two_positions!(_events, _s1, _s2, p1, p2) when not is_nil(p1) and not is_nil(p2),
    do: {p1, p2}

  defp find_two_positions!([%Event{seq: s1} = event | rest], s1, s2, nil, p2),
    do: find_two_positions!(rest, s1, s2, position(event), p2)

  defp find_two_positions!([%Event{seq: s2} = event | rest], s1, s2, p1, nil),
    do: find_two_positions!(rest, s1, s2, p1, position(event))

  defp find_two_positions!([_ | rest], s1, s2, p1, p2),
    do: find_two_positions!(rest, s1, s2, p1, p2)

  defp find_two_positions!([], s1, _s2, nil, _p2), do: raise(KeyError, key: s1, term: %{})
  defp find_two_positions!([], _s1, s2, _p1, nil), do: raise(KeyError, key: s2, term: %{})

  # Pair each projected message with the seq of the event that produced it, so a
  # caller can name a range without re-deriving the drop rule.
  defp project_indexed(%Event{seq: seq} = event) do
    Enum.map(project(event), &{seq, &1})
  end

  # A projection REPRODUCES a message; it never re-derives one. Every field comes
  # straight out of the event, and the struct is built directly rather than through
  # `Message.system/1` and friends.
  #
  # Going through the constructors was wrong three ways, each found by a test:
  #
  #   * they stamp `created_at` from the clock, so the fold was not deterministic —
  #     re-materializing after each append rewrote every timestamp to the moment of
  #     the last append, and two folds of one log could never compare equal;
  #   * they take only the fields their signature names, so `metadata` and `name`
  #     were dropped. `metadata` is where multimodal content lives
  #     (`metadata.content_parts`, which all three provider adapters read back), so
  #     a vision run silently lost its images while appearing to work;
  #   * they COERCE their input. `Message.user/2` treats list content as content
  #     parts and calls `ContentPart.to_text/1`, which only knows `%ContentPart{}`
  #     — so a hand-built message whose content is a list of plain maps crashed the
  #     fold with a `FunctionClauseError`.
  #
  # Building the struct sidesteps all three. It also skips validation, which is
  # correct here: these fields were validated when the message was first created,
  # and a projection that "fixes up" history is a projection that lies about it.
  #
  # For the same reason, the fold FILTERS NOTHING. The plan called for skipping an
  # assistant event with neither content nor tool calls, on the grounds that some
  # providers reject an empty assistant turn — but that is a fact about what a
  # *request* may contain, not about what happened, and this is history. Dropping
  # it was measurably a D2 break: `Context.last_message/1` returned the user
  # message instead, `BasicAgent.extract_output/2` found nothing, and a run whose
  # model replied with empty content (a content filter, a `max_tokens` cutoff, a
  # provider hiccup, streaming before the first delta) turned from `{:ok, ""}` into
  # `{:error, :no_output}`. If a provider needs empty turns removed, the request
  # builder is where that belongs; the fold reproduces, it does not decide.
  defp project(%Event{type: :system_message} = event), do: [reproduce(:system, event)]
  defp project(%Event{type: :user_message} = event), do: [reproduce(:user, event)]
  defp project(%Event{type: :assistant_message} = event), do: [reproduce(:assistant, event)]
  defp project(%Event{type: :tool_result} = event), do: [reproduce(:tool, event)]
  defp project(%Event{}), do: []

  defp reproduce(role, %Event{time: time, data: data}) do
    %Message{
      role: role,
      content: Map.get(data, :content),
      reasoning_content: Map.get(data, :reasoning_content),
      tool_calls: Map.get(data, :tool_calls) || [],
      tool_call_id: Map.get(data, :tool_call_id),
      name: Map.get(data, :name),
      metadata: Map.get(data, :metadata) || %{},
      created_at: time
    }
  end

  defp seed_event(%Message{role: :system} = msg), do: {:system_message, message_data(msg)}
  defp seed_event(%Message{role: :user} = msg), do: {:user_message, message_data(msg)}

  defp seed_event(%Message{role: :assistant} = msg) do
    {:assistant_message,
     msg |> message_data() |> Map.put(:tool_calls, msg.tool_calls || []) |> put_reasoning(msg)}
  end

  defp seed_event(%Message{role: :tool} = msg) do
    {:tool_result, msg |> message_data() |> Map.put(:tool_call_id, msg.tool_call_id)}
  end

  defp seed_event(_other), do: :skip

  # `name` is stored for every role, not just `:tool` — it is legal on all four
  # and OpenAI uses it, and the projection reads it back from here.
  defp message_data(%Message{} = msg) do
    %{content: msg.content, metadata: msg.metadata || %{}, name: msg.name}
  end

  defp put_reasoning(data, %Message{reasoning_content: nil}), do: data

  defp put_reasoning(data, %Message{reasoning_content: r}),
    do: Map.put(data, :reasoning_content, r)
end
