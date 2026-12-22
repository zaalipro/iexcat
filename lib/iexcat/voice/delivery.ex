defmodule Iexcat.Voice.Delivery do
  @moduledoc """
  The web search results waiting to be read out, and the rules that decide
  whether an answer was heard. Plain functions, with no processes and no
  timers: the session process holds the timers and applies the decisions.

  - `queue` holds the waiting searches, the next one first.
  - `current` is the answer being read out: its search, whether some of its
    audio was sent to the browser (`audio`) and whether the browser
    acknowledged playing its first sentence (`acked`).
  - `paused` holds the queue after an answer that didn't complete (see
    `finish/3`), until the next user message (`resume/1`).
  - `voice` is the session's continuous voice flag. `waiting?/1` leaves it
    out, since the push-to-talk chain delivers without it.
  """

  alias Iexcat.Searches
  alias Iexcat.Searches.Search

  defstruct queue: [], paused: false, voice: false, current: nil

  @type answer :: %{search: Search.t(), audio: boolean(), acked: boolean()}
  @type t :: %__MODULE__{
          queue: [Search.t()],
          paused: boolean(),
          voice: boolean(),
          current: answer() | nil
        }
  @type outcome :: :completed | :empty | :stopped | :failed | :lost | :ack_timeout | :cancelled
  @type result :: :delivered | :unheard | :cancelled

  # A failed Brain or Mouth call, a lost channel or a missing acknowledgement
  # counts as heard only once the first sentence was played.
  @cut_off [:failed, :lost, :ack_timeout]

  @doc "A queue of these searches, in order, not paused and with no answer current."
  @spec new([Search.t()]) :: t()
  def new(searches) when is_list(searches), do: %__MODULE__{queue: searches}

  @doc "Adds a search at the end of the queue."
  @spec push(t(), Search.t()) :: t()
  def push(%__MODULE__{queue: queue} = t, %Search{} = search),
    do: %{t | queue: queue ++ [search]}

  @doc "Adds a search at the front of the queue."
  @spec push_front(t(), Search.t()) :: t()
  def push_front(%__MODULE__{queue: queue} = t, %Search{} = search),
    do: %{t | queue: [search | queue]}

  @doc "Removes the search with this id from the queue."
  @spec drop(t(), integer()) :: t()
  def drop(%__MODULE__{queue: queue} = t, id),
    do: %{t | queue: Enum.reject(queue, &(&1.id == id))}

  @doc """
  Moves the queued search with this id to the front. An id that isn't queued
  changes nothing.
  """
  @spec move_front(t(), integer()) :: t()
  def move_front(%__MODULE__{queue: queue} = t, id) do
    case pop(queue, id) do
      {search, rest} -> %{t | queue: [search | rest]}
      :error -> t
    end
  end

  @doc """
  The queued search for the same query, or nil. Queries are compared with
  `Iexcat.Searches.normalize/1`, so case, spacing and quote style don't
  matter.
  """
  @spec find(t(), String.t()) :: Search.t() | nil
  def find(%__MODULE__{queue: queue}, query) do
    key = Searches.normalize(query)
    Enum.find(queue, &(Searches.normalize(&1.query) == key))
  end

  @doc "Takes the head of the queue as the answer to read out (`current`)."
  @spec next(t()) :: {Search.t(), t()} | :empty
  def next(%__MODULE__{queue: []}), do: :empty
  def next(%__MODULE__{queue: [search | rest]} = t), do: {search, make_current(t, search, rest)}

  @doc "Takes the queued search with this id as the answer to read out (`current`)."
  @spec take(t(), integer()) :: {Search.t(), t()} | :error
  def take(%__MODULE__{queue: queue} = t, id) do
    case pop(queue, id) do
      {search, rest} -> {search, make_current(t, search, rest)}
      :error -> :error
    end
  end

  @doc """
  Clears the current answer, with no pause and without putting it back: its
  search is no longer waiting to be read out (dropped elsewhere).
  """
  @spec skip(t()) :: t()
  def skip(%__MODULE__{} = t), do: %{t | current: nil}

  @doc """
  Some of the current answer's audio was sent to the browser. Without a
  current answer, does nothing.
  """
  @spec audio_sent(t()) :: t()
  def audio_sent(%__MODULE__{} = t), do: mark(t, :audio)

  @doc """
  The browser played the current answer's first sentence. Without a current
  answer, does nothing.
  """
  @spec acked(t()) :: t()
  def acked(%__MODULE__{} = t), do: mark(t, :acked)

  @doc "Holds the queue until `resume/1`."
  @spec pause(t()) :: t()
  def pause(%__MODULE__{} = t), do: %{t | paused: true}

  @doc "Lifts the pause. The session calls it when a user message is saved."
  @spec resume(t()) :: t()
  def resume(%__MODULE__{} = t), do: %{t | paused: false}

  @doc "Sets the continuous voice flag."
  @spec voice(t(), boolean()) :: t()
  def voice(%__MODULE__{} = t, on) when is_boolean(on), do: %{t | voice: on}

  @doc """
  True when a search is queued, the queue isn't paused and no answer is
  current. The voice flag is left out.
  """
  @spec waiting?(t()) :: boolean()
  def waiting?(%__MODULE__{queue: queue, paused: paused, current: current}),
    do: queue != [] and not paused and current == nil

  @doc """
  True when the current answer's audio was sent and the browser acknowledged
  its first sentence: from then on the answer counts as heard, however it
  ends. False without a current answer.
  """
  @spec heard?(t()) :: boolean()
  def heard?(%__MODULE__{current: current}), do: match?(%{audio: true, acked: true}, current)

  @doc """
  Ends the current answer and clears `current`. `search` is the caller's
  latest row of that search: it is returned with the result, and an
  `:unheard` answer puts it back at the front of the queue, in place of any
  copy queued meanwhile.

  | Outcome | Condition | Result |
  |---|---|---|
  | `:completed` | | `:delivered` |
  | `:empty` | | `:unheard` |
  | `:stopped` | some audio was sent | `:delivered` |
  | `:stopped` | otherwise | `:unheard` |
  | `:failed`, `:lost`, `:ack_timeout` | `heard?/1`: audio was sent and acked | `:delivered` |
  | `:failed`, `:lost`, `:ack_timeout` | otherwise | `:unheard` |
  | `:cancelled` | | `:cancelled`, not put back |

  Every outcome but `:completed` pauses the queue, and none lifts a pause.
  """
  @spec finish(t(), outcome(), Search.t()) :: {result(), Search.t(), t()}
  def finish(%__MODULE__{} = t, outcome, %Search{} = search) do
    result = result(outcome, t)
    t = %{t | current: nil, paused: t.paused or outcome != :completed}
    t = if result == :unheard, do: t |> drop(search.id) |> push_front(search), else: t
    {result, search, t}
  end

  @doc """
  The delivery timings in milliseconds: the quiet gap before an answer, a
  search's deadline, and the margin added to the first sentence's audio
  length while waiting for its acknowledgement. Read from
  `config :iexcat, :web_search_timing`, over the defaults.
  """
  @spec timing() :: %{gap_ms: integer(), deadline_ms: integer(), ack_margin_ms: integer()}
  def timing do
    config = Application.get_env(:iexcat, :web_search_timing, [])

    %{
      gap_ms: Keyword.get(config, :gap_ms, 1_500),
      deadline_ms: Keyword.get(config, :deadline_ms, 60_000),
      ack_margin_ms: Keyword.get(config, :ack_margin_ms, 5_000)
    }
  end

  @doc """
  How long to wait for the first sentence's played acknowledgement after its
  last chunk was sent: the length of `bytes` of 16-bit mono PCM at `rate` Hz,
  plus the margin.
  """
  @spec ack_timeout_ms(non_neg_integer(), pos_integer()) :: integer()
  def ack_timeout_ms(bytes, rate), do: div(bytes * 1000, 2 * rate) + timing().ack_margin_ms

  defp make_current(t, search, queue),
    do: %{t | queue: queue, current: %{search: search, audio: false, acked: false}}

  defp mark(%__MODULE__{current: nil} = t, _flag), do: t
  defp mark(%__MODULE__{current: answer} = t, flag), do: %{t | current: %{answer | flag => true}}

  defp pop(queue, id) do
    case Enum.find_index(queue, &(&1.id == id)) do
      nil -> :error
      index -> List.pop_at(queue, index)
    end
  end

  defp result(:completed, _t), do: :delivered
  defp result(:empty, _t), do: :unheard
  defp result(:cancelled, _t), do: :cancelled
  defp result(:stopped, %__MODULE__{current: %{audio: true}}), do: :delivered
  defp result(:stopped, _t), do: :unheard

  defp result(outcome, t) when outcome in @cut_off,
    do: if(heard?(t), do: :delivered, else: :unheard)
end
