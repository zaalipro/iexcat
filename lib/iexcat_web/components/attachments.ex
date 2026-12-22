defmodule IexcatWeb.AttachmentComponents do
  @moduledoc """
  The files the user attaches: `composer_files/1`, the row of tiles above the
  text field for those that wait for the next message, and `attached/1`, the
  files of a sent message. The `Attach` hook (assets/js/attach.js) takes the
  files in.
  """
  use IexcatWeb, :html

  alias Iexcat.Attachments

  attr :pending, :list, required: true, doc: "from Iexcat.Attachments.pending/1"
  attr :upload, :any, required: true, doc: "the LiveView upload"

  def composer_files(assigns) do
    ~H"""
    <ul id="attachments" class="tiles" role="list" aria-label="Attached files">
      <li :for={file <- @pending} id={"attached-#{file.id}"} class="tile" data-file title={file.name}>
        <.tile kind={Attachments.kind(file)} name={file.name}>
          <img
            :if={Attachments.kind(file) == :image}
            src={~p"/attachments/#{file.id}"}
            alt={file.name}
          />
          <video
            :if={Attachments.kind(file) == :video}
            src={~p"/attachments/#{file.id}" <> "#t=0.1"}
            muted
            playsinline
            preload="metadata"
          />
        </.tile>
        <button
          type="button"
          phx-click="detach"
          phx-value-id={file.id}
          title="Remove"
          aria-label={"Remove #{file.name}"}
        >
          <.icon name="hero-x-mark-mini" class="size-3" />
        </button>
      </li>
      <li
        :for={entry <- @upload.entries}
        id={"uploading-#{entry.ref}"}
        class="tile is-uploading"
        style={"--p: #{entry.progress}"}
        data-uploading
        title={entry.client_name}
      >
        <.tile kind={client_kind(entry.client_type)} name={entry.client_name}>
          <.live_img_preview :if={client_kind(entry.client_type) == :image} entry={entry} />
        </.tile>
        <span class="ring" role="progressbar" aria-valuenow={entry.progress} aria-label="Uploading"></span>
        <button
          type="button"
          phx-click="cancel_upload"
          phx-value-ref={entry.ref}
          title="Cancel"
          aria-label={"Cancel #{entry.client_name}"}
        >
          <.icon name="hero-x-mark-mini" class="size-3" />
        </button>
      </li>
    </ul>
    """
  end

  attr :kind, :atom, required: true
  attr :name, :string, required: true
  slot :inner_block, required: true

  defp tile(assigns) do
    ~H"""
    <span class={["tile-body", "is-#{@kind}"]}>
      {render_slot(@inner_block)}
      <.icon :if={@kind != :image} name={icon_of(@kind)} class="size-5" />
      <span :if={@kind in [:pdf, :text]} class="tile-name">{@name}</span>
    </span>
    """
  end

  # What the browser takes it for. The server looks into the file once it is there.
  defp client_kind("image/" <> _), do: :image
  defp client_kind("video/" <> _), do: :video
  defp client_kind("application/pdf"), do: :pdf
  defp client_kind(_type), do: :text

  defp icon_of(:video), do: "hero-play-solid"
  defp icon_of(_kind), do: "hero-document-text"

  attr :files, :list, required: true

  @doc "The files of a sent message. A click opens one in a new tab."
  def attached(assigns) do
    ~H"""
    <div :if={@files != []} class="attached">
      <%= for file <- @files, url = ~p"/attachments/#{file.id}" do %>
        <%= case Attachments.kind(file) do %>
          <% :image -> %>
            <a href={url} target="_blank" rel="noopener" title={file.name}>
              <img src={url} alt={file.name} loading="lazy" />
            </a>
          <% :video -> %>
            <video src={url} controls playsinline preload="metadata" title={file.name}></video>
          <% kind -> %>
            <a href={url} target="_blank" rel="noopener" class="attached-file">
              <.icon name={icon_of(kind)} class="size-4" />
              <span class="one-line">{file.name}</span>
            </a>
        <% end %>
      <% end %>
    </div>
    """
  end
end
