defmodule Iexcat.Brain.StreamTest do
  use ExUnit.Case, async: true

  alias Iexcat.Brain
  alias Iexcat.Brain.{Anthropic, OpenAIResponses, SSE}

  # A comment, a CRLF event, a two-line data field with a non-ASCII word, a
  # data field without the optional space, and the end marker.
  @stream ": keep-alive\n\n" <>
            "event: message_start\r\ndata: {\"a\":1}\r\n\r\n" <>
            "event: note\ndata: hello გამარჯობა\ndata: second line\n\n" <>
            "data:nospace\n\n" <>
            "data: [DONE]\n\n"

  @events [
    %{event: "message_start", data: ~s({"a":1})},
    %{event: "note", data: "hello გამარჯობა\nsecond line"},
    %{event: nil, data: "nospace"}
  ]

  # Decoded events through an adapter, from the accumulator brain.ex starts with.
  defp reduce(adapter, events, acc \\ Brain.new_acc()) do
    Enum.reduce(events, acc, fn event, acc ->
      assert {:ok, acc} = adapter.handle(event, acc, &send(self(), &1))
      acc
    end)
  end

  test "a stream in one piece is its events, without comments or the end marker" do
    assert SSE.parse(@stream) == {@events, ""}
  end

  # brain.ex puts the leftover in front of the next chunk.
  test "a stream cut in two at any byte gives the same events" do
    {crlf, 4} = :binary.match(@stream, "\r\n\r\n")
    {letter, 3} = :binary.match(@stream, "გ")
    offsets = Enum.to_list(0..byte_size(@stream))
    assert [crlf + 1, crlf + 2, crlf + 3, letter + 1, letter + 2] -- offsets == []

    for offset <- offsets do
      <<first::binary-size(offset), second::binary>> = @stream
      {events, rest} = SSE.parse(first)
      {more, rest} = SSE.parse(rest <> second)
      assert {events ++ more, rest} == {@events, ""}, "cut at byte #{offset}"
    end
  end

  test "an unfinished event waits in the leftover" do
    assert SSE.parse("data: one\n\ndata: tw") == {[%{event: nil, data: "one"}], "data: tw"}
  end

  test "nothing after the end marker is read" do
    assert SSE.parse("data: one\n\ndata: [DONE]\n\ndata: two\n\ndata: thr") ==
             {[%{event: nil, data: "one"}], ""}
  end

  test "anthropic events become text, a tool call and usage" do
    usage = %{
      "input_tokens" => 10,
      "cache_creation_input_tokens" => 5,
      "cache_read_input_tokens" => 100,
      "output_tokens" => 1
    }

    start = fn i, b -> %{"type" => "content_block_start", "index" => i, "content_block" => b} end
    delta = fn i, d -> %{"type" => "content_block_delta", "index" => i, "delta" => d} end
    text = fn text -> delta.(0, %{"type" => "text_delta", "text" => text}) end
    json = fn part -> delta.(1, %{"type" => "input_json_delta", "partial_json" => part}) end
    tool = %{"type" => "tool_use", "id" => "toolu_1", "name" => "search", "input" => %{}}

    acc =
      reduce(Anthropic, [
        %{"type" => "message_start", "message" => %{"id" => "msg_1", "usage" => usage}},
        start.(0, %{"type" => "text", "text" => ""}),
        %{"type" => "ping"},
        text.("Let me "),
        text.("look."),
        %{"type" => "content_block_stop", "index" => 0},
        start.(1, tool),
        json.(""),
        json.(~s({"query": "თბი)),
        json.(~s(ლისი", "n")),
        json.(": 3}"),
        %{"type" => "content_block_stop", "index" => 1},
        %{"type" => "message_delta", "delta" => %{}, "usage" => %{"output_tokens" => 42}},
        %{"type" => "message_stop"}
      ])

    assert IO.iodata_to_binary(acc.text) == "Let me look."
    assert_received {:text, "Let me "}
    assert_received {:text, "look."}
    assert %{1 => %{id: "toolu_1", name: "search", args: args}} = acc.calls
    assert map_size(acc.calls) == 1
    assert Jason.decode!(args) == %{"query" => "თბილისი", "n" => 3}
    # Cached input counts as input; the later event without input keeps it.
    assert acc.usage == %{input_tokens: 115, output_tokens: 42}
  end

  test "an anthropic error event is an error with the event in it" do
    error = %{"type" => "overloaded_error", "message" => "Overloaded"}
    event = %{"type" => "error", "error" => error}
    assert Anthropic.handle(event, Brain.new_acc(), fn _ -> :ok end) == {:error, event}
  end

  test "responses events become text, a function call and usage" do
    item = fn kind, i, item ->
      %{"type" => "response.output_item." <> kind, "output_index" => i, "item" => item}
    end

    text = fn delta -> %{"type" => "response.output_text.delta", "delta" => delta} end
    type = "response.function_call_arguments.delta"
    args = fn delta -> %{"type" => type, "output_index" => 1, "delta" => delta} end
    call = %{"type" => "function_call", "id" => "fc_1", "call_id" => "call_1", "name" => "wx"}

    acc =
      reduce(OpenAIResponses, [
        %{"type" => "response.created", "response" => %{"id" => "resp_1"}},
        item.("added", 0, %{"type" => "message"}),
        text.("One "),
        text.("moment."),
        item.("done", 0, %{"type" => "message"}),
        item.("added", 1, Map.put(call, "arguments", "")),
        args.(~s({"city":)),
        args.(~s("Tbi))
      ])

    assert acc.calls == %{1 => %{id: "call_1", name: "wx", args: ~s({"city":"Tbi)}}

    # The finished item's arguments replace the ones collected from deltas.
    usage = %{"input_tokens" => 20, "output_tokens" => 7, "total_tokens" => 27}
    done = item.("done", 1, Map.put(call, "arguments", ~s({"city":"Tbilisi"})))
    completed = %{"type" => "response.completed", "response" => %{"usage" => usage}}
    acc = reduce(OpenAIResponses, [done, completed], acc)

    assert IO.iodata_to_binary(acc.text) == "One moment."
    assert %{1 => %{id: "call_1", name: "wx", args: args}} = acc.calls
    assert Jason.decode!(args) == %{"city" => "Tbilisi"}
    assert acc.usage == %{input_tokens: 20, output_tokens: 7}
  end

  test "a failed response is an error with its reason" do
    error = %{"code" => "server_error", "message" => "boom"}
    failed = %{"type" => "response.failed", "response" => %{"id" => "resp_1", "error" => error}}
    acc = Brain.new_acc()
    assert OpenAIResponses.handle(failed, acc, fn _ -> :ok end) == {:error, %{"error" => error}}
  end
end
