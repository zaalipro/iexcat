defmodule Iexcat.Keys do
  @moduledoc """
  Tries a provider's keys in turn (see `Iexcat.Settings.keys/1`).

  A call goes first to the key that last worked for that provider, then to
  the others in list order, each at most once. Only an error another key
  might not have (rejected, refused, out of credits, rate limited, terms not
  accepted) moves on to the next key; any other error, or a success, ends
  the call. The working key is remembered in memory by its SHA-256, so a
  restart starts again from the main key.

  The GenServer only owns the table; calls run in the caller.
  """
  use GenServer

  alias Iexcat.ProviderError

  @table __MODULE__
  @rotate [:auth, :forbidden, :quota, :rate_limited, :terms_required]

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
  """
  @spec with_rotation(String.t(), [String.t()], (String.t() -> result)) :: result
        when result: term()
  def with_rotation(name, [], _fun),
    do: {:error, %ProviderError{provider: provider(name), kind: :auth, detail: "no key stored"}}

  def with_rotation(name, keys, fun) do
    keys
    |> ordered(name)
    |> Enum.reduce_while(nil, fn key, last ->
      case fun.(key) do
        {:error, %ProviderError{kind: kind}} = error when kind in @rotate ->
          {:cont, if(kind == :auth and last != nil, do: last, else: error)}

        result ->
          if ok?(result), do: remember(name, key)
          {:halt, result}
      end
    end)
  end

  @doc "The index in `keys` of the key that last worked for `name`, or nil."
  @spec in_use(String.t(), [String.t()]) :: non_neg_integer() | nil
  def in_use(name, keys) do
    case :ets.lookup(@table, name) do
      [{^name, hash}] -> Enum.find_index(keys, &(fingerprint(&1) == hash))
      [] -> nil
    end
  end

  # The same key saved twice (say, as main and as a backup) is tried once.
  defp ordered(keys, name) do
    keys = Enum.uniq(keys)

    case in_use(name, keys) do
      nil -> keys
      i -> [Enum.at(keys, i) | List.delete_at(keys, i)]
    end
  end

  defp remember(name, key) do
    hash = fingerprint(key)
    if :ets.lookup(@table, name) != [{name, hash}], do: :ets.insert(@table, {name, hash})
  end

  defp ok?(:ok), do: true
  defp ok?(result) when is_tuple(result) and elem(result, 0) == :ok, do: true
  defp ok?(_result), do: false

  defp fingerprint(key), do: :crypto.hash(:sha256, key)

  defp provider("groq"), do: :groq
  defp provider("elevenlabs"), do: :elevenlabs
  defp provider("brain"), do: :brain
end
