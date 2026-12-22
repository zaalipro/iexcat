defmodule Iexcat.Sessions do
  @moduledoc """
  Sessions and their messages.

  Creating, renaming, pinning and deleting a session broadcasts
  `{:workspace_changed}` on `"workspace"`, so every open rail reloads.
  """

  import Ecto.Query

  alias Iexcat.Repo
  alias Iexcat.Sessions.{Message, Session}
  alias Iexcat.Voice.SessionServer

  @default_title "New session"

  @spec create_session(integer()) :: {:ok, Session.t()} | {:error, Ecto.Changeset.t()}
  def create_session(project_id) do
    with {:ok, session} <- Repo.insert(%Session{project_id: project_id, title: @default_title}) do
      workspace_changed()
      {:ok, session}
    end
  end

  @doc """
  Sessions of a project in rail order: pinned first, the most recently pinned
  on top, then newest updated first.
  """
  @spec list_sessions(integer()) :: [Session.t()]
  def list_sessions(project_id), do: project_id |> rail_order() |> Repo.all()

  defp rail_order(project_id) do
    from(s in Session,
      where: s.project_id == ^project_id,
      order_by: [asc: is_nil(s.pinned_at), desc: s.pinned_at, desc: s.updated_at, desc: s.id]
    )
  end

  @doc """
  The project's first session in rail order, or a new one when it has none.
  One immediate transaction, so two tabs reopening an emptied project share
  the new session.
  """
  @spec first_or_create_session(integer()) :: {:ok, Session.t()}
  def first_or_create_session(project_id) do
    {:ok, {session, created?}} =
      Repo.transaction(
        fn ->
          case project_id |> rail_order() |> limit(1) |> Repo.one() do
            nil -> {Repo.insert!(%Session{project_id: project_id, title: @default_title}), true}
            session -> {session, false}
          end
        end,
        mode: :immediate
      )

    if created?, do: workspace_changed()
    {:ok, session}
  end

  @spec get_session!(integer() | String.t()) :: Session.t()
  def get_session!(id), do: Repo.get!(Session, id)

  @spec get_session(integer() | String.t()) :: Session.t() | nil
  def get_session(id), do: Repo.get(Session, id)

  @doc """
  Renames the session. Its `updated_at` stays: the rail orders sessions by
  activity, so a renamed session keeps its place.
  """
  @spec rename_session(Session.t(), String.t()) ::
          {:ok, Session.t()} | {:error, Ecto.Changeset.t()}
  def rename_session(%Session{} = session, title) do
    changeset = Session.changeset(session, %{title: title})

    with {:ok, %{title: title}} <- Ecto.Changeset.apply_action(changeset, :update) do
      Repo.update_all(where(Session, id: ^session.id), set: [title: title])
      workspace_changed()
      {:ok, %{session | title: title}}
    end
  end

  @doc """
  Pins the session on top of the pinned ones, or unpins it. `updated_at`
  stays, so an unpinned session goes back to its place.
  """
  @spec pin_session(Session.t(), boolean()) :: {:ok, Session.t()}
  def pin_session(%Session{} = session, pinned?) do
    pinned_at = if pinned?, do: DateTime.utc_now()
    Repo.update_all(where(Session, id: ^session.id), set: [pinned_at: pinned_at])
    workspace_changed()
    {:ok, %{session | pinned_at: pinned_at}}
  end

  @doc """
  Deletes the session with its messages (`ON DELETE CASCADE`). Its live
  process is stopped first, so nothing it is doing writes to it afterwards.
  """
  @spec delete_session(Session.t()) :: :ok
  def delete_session(%Session{id: id}) do
    :ok = SessionServer.stop(id)
    Repo.delete_all(where(Session, id: ^id))
    workspace_changed()
    :ok
  end

  defp workspace_changed,
    do: Phoenix.PubSub.broadcast(Iexcat.PubSub, "workspace", {:workspace_changed})

  @doc "The most recently updated session across all projects."
  @spec latest_session() :: Session.t() | nil
  def latest_session do
    from(s in Session, order_by: [desc: s.updated_at, desc: s.id], limit: 1) |> Repo.one()
  end

  @doc """
  Adds a message and touches the session's `updated_at`. The first user message
  titles a session still called "New session" with its first 6 words.
  """
  @spec add_message(integer(), map()) :: {:ok, Message.t()} | {:error, Ecto.Changeset.t()}
  def add_message(session_id, attrs) do
    Repo.transaction(fn ->
      session = get_session!(session_id)

      message =
        %Message{session_id: session_id}
        |> Message.changeset(attrs)
        |> Repo.insert()
        |> case do
          {:ok, message} -> message
          {:error, changeset} -> Repo.rollback(changeset)
        end

      session
      |> Ecto.Changeset.change(updated_at: DateTime.utc_now())
      |> maybe_title(session, message)
      |> Repo.update!()

      message
    end)
  end

  defp maybe_title(changeset, %Session{title: @default_title}, %Message{role: "user"} = m) do
    case m.content |> to_string() |> String.split() |> Enum.take(6) |> Enum.join(" ") do
      "" -> changeset
      title -> Ecto.Changeset.put_change(changeset, :title, title)
    end
  end

  defp maybe_title(changeset, _session, _message), do: changeset

  @spec update_message(Message.t(), map()) :: {:ok, Message.t()} | {:error, Ecto.Changeset.t()}
  def update_message(%Message{} = message, attrs) do
    message |> Message.changeset(attrs) |> Repo.update()
  end

  @doc "Deletes the message. Deleting one that is already gone is fine."
  @spec delete_message(Message.t()) :: :ok
  def delete_message(%Message{id: id}) do
    Repo.delete_all(where(Message, id: ^id))
    :ok
  end

  @doc "Non-compacted messages, oldest first."
  @spec active_messages(integer()) :: [Message.t()]
  def active_messages(session_id) do
    session_id |> messages_query() |> where([m], not m.compacted) |> Repo.all()
  end

  @doc "All messages, oldest first."
  @spec transcript(integer()) :: [Message.t()]
  def transcript(session_id), do: session_id |> messages_query() |> Repo.all()

  @doc """
  Marks the messages with `ids` as compacted and stores `summary`. The ids are
  exactly the messages the summary covers: rows added while it was being
  written stay active.
  """
  @spec compact(integer(), [integer()], String.t()) :: :ok
  def compact(session_id, ids, summary) do
    {:ok, :ok} =
      Repo.transaction(fn ->
        from(m in Message, where: m.session_id == ^session_id and m.id in ^ids)
        |> Repo.update_all(set: [compacted: true])

        session_id |> get_session!() |> Ecto.Changeset.change(summary: summary) |> Repo.update!()
        :ok
      end)

    :ok
  end

  defp messages_query(session_id) do
    from(m in Message, where: m.session_id == ^session_id, order_by: [asc: m.id])
  end
end
