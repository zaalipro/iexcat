defmodule Iexcat.Brain.FilesTest do
  use ExUnit.Case, async: true

  alias Iexcat.Brain.{Anthropic, OpenAIChat, OpenAIResponses, Request}

  @config %{format: "", base_url: "", model: "m", api_key: nil}
  @request %Request{
    messages: [
      %{
        role: :user,
        content: [
          %{type: :image, id: 1, name: "a.png", media_type: "image/png", data: "aW1n"},
          %{type: :video, id: 2, name: "b.mp4", media_type: "video/mp4", data: "dmlk"},
          %{type: :pdf, id: 3, name: "c.pdf", media_type: "application/pdf", data: "cGRm"},
          %{type: :text, text: "What are these?"}
        ]
      }
    ]
  }

  test "Chat Completions" do
    {_path, %{messages: messages}} = OpenAIChat.request(@config, @request)

    assert messages == [
             %{
               role: "user",
               content: [
                 %{type: "image_url", image_url: %{url: "data:image/png;base64,aW1n"}},
                 %{type: "video_url", video_url: %{url: "data:video/mp4;base64,dmlk"}},
                 %{
                   type: "file",
                   file: %{filename: "c.pdf", file_data: "data:application/pdf;base64,cGRm"}
                 },
                 %{type: "text", text: "What are these?"}
               ]
             }
           ]
  end

  test "Responses" do
    {_path, %{input: input}} = OpenAIResponses.request(@config, @request)

    assert input == [
             %{
               role: "user",
               content: [
                 %{type: "input_image", image_url: "data:image/png;base64,aW1n"},
                 %{type: "input_video", video_url: "data:video/mp4;base64,dmlk"},
                 %{
                   type: "input_file",
                   filename: "c.pdf",
                   file_data: "data:application/pdf;base64,cGRm"
                 },
                 %{type: "input_text", text: "What are these?"}
               ]
             }
           ]
  end

  test "Anthropic Messages" do
    {_path, %{messages: messages}} = Anthropic.request(@config, @request)
    source = &%{type: "base64", media_type: &1, data: &2}

    assert messages == [
             %{
               role: "user",
               content: [
                 %{type: "image", source: source.("image/png", "aW1n")},
                 %{type: "video", source: source.("video/mp4", "dmlk")},
                 %{type: "document", source: source.("application/pdf", "cGRm")},
                 %{type: "text", text: "What are these?"}
               ]
             }
           ]
  end
end
