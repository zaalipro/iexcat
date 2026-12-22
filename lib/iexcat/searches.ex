defmodule Iexcat.Searches do
  @moduledoc """
  Background web searches, stored as rows so a waiting result survives the
  session process stopping or a restart. Only the session process writes
  them, through this module.

  Every write to a search broadcasts `{:searches_changed, session_id}` on
  `"session:<id>"`, so the main screen's list follows it.
  """

  import Ecto.Query

  require Logger

  alias Iexcat.Repo
  alias Iexcat.Searches.Search
  alias Iexcat.Sessions.Message

  @max_query 400
  @max_brain_errors 2
  @lost "It was cut off by a restart; ask again."
  @unreadable "Its results couldn't be read out."

  @doc "Inserts a `running` search."
  @spec start(integer(), String.t()) :: Search.t()
  def start(session_id, query) do
    %Search{session_id: session_id, query: query, status: "running"}
    |> Repo.insert!()
    |> changed()
  end

  @doc "Ends a search: `ready` with its provider and digest, or `failed` with the error."
  @spec finish(
          Search.t(),
          {:ok, %{provider: String.t(), digest: String.t()}} | {:error, String.t()}
        ) :: Search.t()
  def finish(%Search{} = search, {:ok, %{provider: provider, digest: digest}}),
    do: save(search, status: "ready", provider: provider, digest: digest, finished_at: now())

  def finish(%Search{} = search, {:error, error}),
    do: save(search, status: "failed", error: error, finished_at: now())

  @doc "Its answer was heard."
  @spec delivered(Search.t()) :: Search.t()
  def delivered(%Search{} = search), do: save(search, status: "delivered", delivered_at: now())

  @doc "The user dropped it, so it leaves the list and the queue."
  @spec cancel(Search.t()) :: Search.t()
  def cancel(%Search{} = search), do: save(search, status: "cancelled")

  @doc """
  Counts a Brain error while reading the search out. The second one marks a
  search with results `failed`, so a short failure notice is read out instead
  of the results. A failed or lost search is already that notice: it keeps
  its status and its own failure text, and only the count changes.
  """
  @spec brain_error(Search.t()) :: Search.t()
  def brain_error(%Search{brain_errors: count} = search) do
    case count + 1 do
      n when n >= @max_brain_errors and is_nil(search.error) ->
        save(search, brain_errors: n, status: "failed", error: @unreadable)

      n ->
        save(search, brain_errors: n)
    end
  end

  @doc "The session's search with this id, or nil (also for another session's)."
  @spec get(integer(), integer()) :: Search.t() | nil
  def get(session_id, id), do: Repo.get_by(Search, id: id, session_id: session_id)

  @doc "Searches waiting to be read out, in the order they finished."
  @spec queue(integer()) :: [Search.t()]
  def queue(session_id) do
    from(s in Search,
      where: s.session_id == ^session_id and s.status in ~w(ready failed lost),
      order_by: [asc: s.finished_at, asc: s.id]
    )
    |> Repo.all()
  end

  @doc "Searches the main screen lists, running or waiting, oldest first."
  @spec visible(integer()) :: [Search.t()]
  def visible(session_id) do
    from(s in Search,
      where: s.session_id == ^session_id and s.status in ~w(running ready failed lost),
      order_by: [asc: s.inserted_at, asc: s.id]
    )
    |> Repo.all()
  end

  @doc """
  Marks the session's `running` searches `lost`: their tasks died with the
  session process. They are read out as a short notice. Broadcasts only
  when a search changed.
  """
  @spec lose_running(integer()) :: :ok
  def lose_running(session_id) do
    {count, _} = Search |> where(session_id: ^session_id) |> lose()
    if count > 0, do: broadcast(session_id)
    :ok
  end

  @doc """
  Marks every session's `running` searches `lost`. A supervisor child start
  that runs once at boot, before any session process, and keeps no process.
  Nobody listens yet, so it broadcasts nothing. A database that isn't
  migrated yet (dev, before `mix ecto.migrate`) only logs a warning.
  """
  @spec mark_lost_on_boot() :: :ignore
  def mark_lost_on_boot do
    lose(Search)
    :ignore
  rescue
    e in Exqlite.Error ->
      Logger.warning(
        "Could not mark running searches lost (#{e.message}); is the database migrated?"
      )

      :ignore
  end

  defp lose(query) do
    now = now()

    query
    |> where(status: "running")
    |> Repo.update_all(set: [status: "lost", error: @lost, finished_at: now, updated_at: now])
  end

  @doc """
  Deletes the session's `event` messages whose search isn't `delivered`, no
  longer exists or isn't named at all. A crash during a delivery leaves one
  behind, and its search is still queued, so the answer is read out again
  later.
  """
  @spec delete_undelivered_events(integer()) :: :ok
  def delete_undelivered_events(session_id) do
    delivered =
      from(s in Search,
        where: s.session_id == ^session_id and s.status == "delivered",
        select: s.id
      )

    # A row with no search id needs a test of its own: `NULL NOT IN (...)`
    # is never true once a search of the session is delivered.
    from(m in Message,
      where: m.session_id == ^session_id and m.role == "event",
      where:
        is_nil(m.tool_args["search_id"]) or
          m.tool_args["search_id"] not in subquery(delivered)
    )
    |> Repo.delete_all()

    :ok
  end

  @doc """
  The query as it is stored, shown and searched: trimmed, every whitespace
  run (newlines included) made one space, and cut to #{@max_query}
  characters. Never raises: a number becomes its text, and any other term
  that isn't a string gives `""`.
  """
  @spec clean_query(term()) :: String.t()
  def clean_query(query) when is_binary(query) do
    query
    |> String.replace_invalid()
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
    |> String.slice(0, @max_query)
  end

  def clean_query(query) when is_number(query), do: query |> to_string() |> clean_query()
  def clean_query(_query), do: ""

  @doc """
  `clean_query/1` with double quotes made single ones, lowercased: the key
  that spots a repeated search. The model reads a query's double quotes as
  single ones (`Iexcat.Voice.Prompt.quoted/1`), so it may ask again with
  either.
  """
  @spec normalize(term()) :: String.t()
  def normalize(query),
    do: query |> clean_query() |> String.replace("\"", "'") |> String.downcase()

  defp save(search, changes) do
    search |> Ecto.Changeset.change(changes) |> Repo.update!() |> changed()
  end

  defp changed(%Search{session_id: session_id} = search) do
    broadcast(session_id)
    search
  end

  defp broadcast(session_id) do
    Phoenix.PubSub.broadcast(
      Iexcat.PubSub,
      "session:#{session_id}",
      {:searches_changed, session_id}
    )
  end

  defp now, do: DateTime.utc_now()
end
