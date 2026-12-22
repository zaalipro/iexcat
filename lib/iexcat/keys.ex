defmodule Iexcat.Keys do
  @moduledoc """
  Tries a provider's keys in turn (see `Iexcat.Settings.keys/1`).

  A call goes first to the key that last worked for that provider, then to
  the others in list order, each at most once. Only an error another key
  might not have (rejected, refused, out of credits, rate limited, terms not
  accepted) moves on to the next key; any other error, or a success, ends
  the call. The working key is remembered in memory by its SHA-256, along
  with the order of the list it worked in, so a restart starts again from
  the main key, and so does reordering the keys. Adding or removing a key
  keeps it. A call still running on its copy of an old order can't steer
  the new one.

  When every key is rate limited and the provider says when to try again
  (Groq's free tier limits tokens per minute, so a quick back and forth hits
  it), the call waits that long and tries the keys again, for at most 20
  seconds in all: a short pause beats making the user repeat themselves.
  A call that has a cheap fallback passes a lower `max_wait_ms`.

  The GenServer only owns the table; calls run in the caller.
  """
  use GenServer

  alias Iexcat.ProviderError

  @table __MODULE__
  @rotate [:auth, :forbidden, :quota, :rate_limited, :terms_required]
  @max_wait_ms 20_000
  # Groq's hint is exact to the token; a little extra avoids missing by one.
  @margin_ms 500

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    {:ok, nil}
  end

  @doc """
  Calls `fun` with each key until one gives `:ok`, `{:ok, ...}` or a result
  that is not a key problem, and returns that. When every key fails, returns
  the last error, except that a rejected key never hides another key's more
  useful error (a model's terms, running out).

  `max_wait_ms` (default 20 s) caps the rate-limit wait; 0 never waits.
  """
  @spec with_rotation(String.t(), [String.t()], (String.t() -> result), keyword()) :: result
        when result: term()
  def with_rotation(name, keys, fun, opts \\ [])

  def with_rotation(name, [], _fun, _opts),
    do: {:error, %ProviderError{provider: provider(name), kind: :auth, detail: "no key stored"}}

  def with_rotation(name, keys, fun, opts),
    do: attempt(name, keys, fun, Keyword.get(opts, :max_wait_ms, @max_wait_ms))

  defp attempt(name, keys, fun, budget_ms) do
    case pass(name, keys, fun) do
      {:error, %ProviderError{kind: :rate_limited} = e} = error ->
        case wait_ms(e.detail) do
          ms when is_integer(ms) and ms + @margin_ms <= budget_ms ->
            Process.sleep(ms + @margin_ms)
            attempt(name, keys, fun, budget_ms - ms - @margin_ms)

          _ ->
            error
        end

      result ->
        result
    end
  end

  # The same key saved twice (say, as main and as a backup) is tried once.
  defp pass(name, keys, fun) do
    keys = Enum.uniq(keys)

    keys
    |> ordered(name)
    |> Enum.reduce_while(nil, fn key, last ->
      case fun.(key) do
        {:error, %ProviderError{kind: kind}} = error when kind in @rotate ->
          {:cont, if(kind == :auth and last != nil, do: last, else: error)}

        result ->
          if ok?(result), do: remember(name, key, keys)
          {:halt, result}
      end
    end)
  end

  @doc """
  The index in `keys` of the key that last worked for `name`, or nil. Only
  a key that worked in a list with the same order counts: the keys both
  lists share must come in the same order.
  """
  @spec in_use(String.t(), [String.t()]) :: non_neg_integer() | nil
  def in_use(name, keys) do
    case :ets.lookup(@table, name) do
      [{^name, hash, order}] ->
        if same_order?(order, fingerprints(keys)),
          do: Enum.find_index(keys, &(fingerprint(&1) == hash))

      [] ->
        nil
    end
  end

  @doc "Forgets which key last worked for `name`, so the next call starts from the first key."
  @spec forget(String.t()) :: :ok
  def forget(name) do
    :ets.delete(@table, name)
    :ok
  end

  defp ordered(keys, name) do
    case in_use(name, keys) do
      nil -> keys
      i -> [Enum.at(keys, i) | List.delete_at(keys, i)]
    end
  end

  defp remember(name, key, keys) do
    entry = {name, fingerprint(key), fingerprints(keys)}
    if :ets.lookup(@table, name) != [entry], do: :ets.insert(@table, entry)
  end

  defp fingerprints(keys), do: keys |> Enum.uniq() |> Enum.map(&fingerprint/1)

  # Adding or removing a key keeps the order of the others; a reorder doesn't.
  defp same_order?(old, new) do
    shared = MapSet.intersection(MapSet.new(old), MapSet.new(new))
    Enum.filter(old, &(&1 in shared)) == Enum.filter(new, &(&1 in shared))
  end

  # Groq says "Please try again in 7.66s" (or "450ms", "1m2.5s"). Waits
  # beyond the budget, such as a spent daily quota, are not waited out.
  defp wait_ms(detail) when is_binary(detail) do
    case Regex.run(~r/try again in (?:(\d+)h)?(?:(\d+)m(?!s))?(?:(\d+(?:\.\d+)?)(ms|s))?/, detail) do
      [_ | parts] ->
        [h, m, v, unit] = parts ++ List.duplicate("", 4 - length(parts))
        ms = num(h) * 3_600_000 + num(m) * 60_000 + num(v) * if(unit == "ms", do: 1, else: 1000)
        if ms > 0, do: ceil(ms)

      nil ->
        nil
    end
  end

  defp wait_ms(_detail), do: nil

  defp num(""), do: 0
  defp num(text), do: elem(Float.parse(text), 0)

  defp ok?(:ok), do: true
  defp ok?(result) when is_tuple(result) and elem(result, 0) == :ok, do: true
  defp ok?(_result), do: false

  defp fingerprint(key), do: :crypto.hash(:sha256, key)

  defp provider("groq"), do: :groq
  defp provider("elevenlabs"), do: :elevenlabs
  defp provider("cohere"), do: :cohere
  defp provider("brain"), do: :brain
  defp provider("tavily"), do: :tavily
  defp provider("brave"), do: :brave
end
