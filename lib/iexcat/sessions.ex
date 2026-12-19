defmodule Iexcat.Sessions do
  @moduledoc "Sessions and their messages."

  import Ecto.Query

  alias Iexcat.Repo
  alias Iexcat.Sessions.{Message, Session}

  @default_title "New session"

  @spec create_session(integer()) :: {:ok, Session.t()} | {:error, Ecto.Changeset.t()}
  def create_session(project_id) do
    %Session{project_id: project_id, title: @default_title} |> Repo.insert()
  end

  @doc "Sessions of a project, newest updated first."
  @spec list_sessions(integer()) :: [Session.t()]
  def list_sessions(project_id) do
    from(s in Session,
      where: s.project_id == ^project_id,
      order_by: [desc: s.updated_at, desc: s.id]
    )
    |> Repo.all()
  end

  @spec get_session!(integer() | String.t()) :: Session.t()
  def get_session!(id), do: Repo.get!(Session, id)

  @spec get_session(integer()) :: Session.t() | nil
  def get_session(id), do: Repo.get(Session, id)

  @spec rename_session(Session.t(), String.t()) ::
          {:ok, Session.t()} | {:error, Ecto.Changeset.t()}
  def rename_session(%Session{} = session, title) do
    session |> Session.changeset(%{title: title}) |> Repo.update()
  end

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

  @doc "Non-compacted messages, oldest first."
  @spec active_messages(integer()) :: [Message.t()]
  def active_messages(session_id) do
    session_id |> messages_query() |> where([m], not m.compacted) |> Repo.all()
  end

  @doc "All messages, oldest first."
  @spec transcript(integer()) :: [Message.t()]
  def transcript(session_id), do: session_id |> messages_query() |> Repo.all()

  @doc "Marks every active message except the last `keep_recent` as compacted and stores `summary`."
  @spec compact(integer(), non_neg_integer(), String.t()) :: :ok
  def compact(session_id, keep_recent, summary) do
    ids = active_messages(session_id) |> Enum.map(& &1.id)
    to_compact = Enum.take(ids, max(length(ids) - keep_recent, 0))

    {:ok, :ok} =
      Repo.transaction(fn ->
        from(m in Message, where: m.id in ^to_compact) |> Repo.update_all(set: [compacted: true])
        session_id |> get_session!() |> Ecto.Changeset.change(summary: summary) |> Repo.update!()
        :ok
      end)

    :ok
  end

  defp messages_query(session_id) do
    from(m in Message, where: m.session_id == ^session_id, order_by: [asc: m.id])
  end
end
