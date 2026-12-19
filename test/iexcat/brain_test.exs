defmodule Iexcat.BrainTest do
  use ExUnit.Case, async: true

  # Rate-limit retries below can wait up to a minute per call.
  @moduletag timeout: 300_000

  alias Iexcat.Brain
  alias Iexcat.Brain.Request

  @groq %{
    format: "openai_chat",
    base_url: "https://api.groq.com/openai/v1",
    api_key: System.get_env("GROQ_API_KEY"),
    model: "openai/gpt-oss-120b"
  }

  @save_memory %{
    name: "save_memory",
    description: "Save a durable fact about the user to long-term memory.",
    parameters: %{
      "type" => "object",
      "properties" => %{"text" => %{"type" => "string", "description" => "The fact to save."}},
      "required" => ["text"]
    }
  }

  @tag :groq
  test "openai_chat streams text" do
    assert_streams_text(@groq)
  end

  @tag :groq
  test "openai_chat returns a tool call" do
    assert_calls_tool(@groq)
  end

  @tag :groq
  test "openai_chat continues after a tool result" do
    assert_continues(@groq, assert_calls_tool(@groq))
  end

  @tag :groq_responses
  test "openai_responses streams text and tool calls" do
    config = %{@groq | format: "openai_responses"}
    assert_streams_text(config)
    assert_continues(config, assert_calls_tool(config))
  end

  @tag :anthropic
  test "anthropic streams text and tool calls" do
    config = %{
      format: "anthropic",
      base_url: System.get_env("ANTHROPIC_BASE_URL"),
      api_key: System.get_env("ANTHROPIC_API_KEY"),
      model: System.get_env("ANTHROPIC_MODEL", "claude-opus-5-5")
    }

    assert_streams_text(config)
    assert_continues(config, assert_calls_tool(config))
  end

  @tag :groq
  test "list_models works against groq" do
    assert {:ok, ids} = retrying(fn -> Brain.list_models(@groq) end)
    assert "openai/gpt-oss-120b" in ids
  end

  @tag :groq
  test "bad key is :auth" do
    config = %{@groq | api_key: "gsk_invalid"}
    assert {:error, %{kind: :auth}} = Brain.list_models(config)

    request = %Request{messages: [%{role: :user, content: "Hi"}]}
    assert {:error, %{kind: :auth}} = Brain.stream(config, request, fn _ -> :ok end)
  end

  @tag :groq
  test "test_connection reports tools true on groq" do
    assert {:ok, %{tools: true, first_token_ms: ms}} =
             retrying(fn -> Brain.test_connection(@groq) end)

    assert is_integer(ms) and ms > 0
  end

  test "an unset or malformed base url is an error, not a crash" do
    request = %Request{messages: [%{role: :user, content: "Hi"}]}

    for base <- ["", "  ", "api.example.com/v1", "localhost:1"] do
      config = %{@groq | base_url: base}
      assert {:error, %Iexcat.ProviderError{kind: :not_found}} = Brain.list_models(config)

      assert {:error, %Iexcat.ProviderError{kind: :not_found}} =
               Brain.stream(config, request, fn _ -> :ok end)

      assert {:error, %Iexcat.ProviderError{kind: :not_found}} = Brain.test_connection(config)
    end
  end

  defp assert_streams_text(config) do
    request = %Request{
      system: "Answer in one short sentence.",
      messages: [%{role: :user, content: "What is two plus two?"}]
    }

    assert {:ok, %{text: text, usage: usage}} =
             retrying(fn -> Brain.stream(config, request, &send(self(), {:brain, &1})) end)

    assert_received {:brain, {:text, _}}
    assert String.contains?(String.downcase(text), ["4", "four"])
    assert is_integer(usage.input_tokens)
  end

  defp assert_calls_tool(config) do
    request = %Request{
      system: "You are a voice assistant with a memory tool.",
      messages: [
        %{role: :user, content: "Remember that my favourite colour is green. Use the tool."}
      ],
      tools: [@save_memory]
    }

    assert {:ok, result} =
             retrying(fn -> Brain.stream(config, request, &send(self(), {:brain, &1})) end)

    assert [%{id: id, name: "save_memory", arguments: %{"text" => text}} | _] = result.tool_calls
    assert is_binary(id)
    assert String.downcase(text) =~ "green"
    assert_received {:brain, {:tool_call, %{name: "save_memory"}}}
    {request, result}
  end

  defp assert_continues(config, {request, result}) do
    results =
      for call <- result.tool_calls,
          do: %{role: :tool, tool_call_id: call.id, name: call.name, content: "saved"}

    messages =
      request.messages ++
        [%{role: :assistant, content: result.text, tool_calls: result.tool_calls}] ++ results

    assert {:ok, %{text: text}} =
             retrying(fn ->
               Brain.stream(config, %{request | messages: messages}, fn _ -> :ok end)
             end)

    assert String.trim(text) != ""
  end

  # Groq's free tier allows 10 requests a minute per model, shared by every live
  # test on this key. A 429 waits out the window; any other result is returned.
  defp retrying(fun, attempts \\ 6) do
    case fun.() do
      {:error, %{kind: :rate_limited}} when attempts > 1 ->
        Process.sleep(10_000)
        retrying(fun, attempts - 1)

      result ->
        result
    end
  end
end
