defmodule Iexcat.Providers.BraveTest do
  # Not async: Test.FakeBrave points :brave_base_url at itself.
  use ExUnit.Case

  import Test.FakeHttp, only: [requests: 1]

  alias Iexcat.ProviderError
  alias Iexcat.Providers.Brave
  alias Test.FakeBrave

  # {status, Brave's error code, kind}. The statuses are the ones Brave's
  # docs give; several would mean another kind to the generic classifier.
  @codes [
    {422, "SUBSCRIPTION_TOKEN_INVALID", :auth},
    {403, "SUBSCRIPTION_TOKEN_INACTIVE", :forbidden},
    {403, "SUBSCRIPTION_TOKEN_DEACTIVATED", :forbidden},
    {403, "API_KEY_EXPIRED", :forbidden},
    {403, "API_KEY_NOT_GRANTED", :forbidden},
    {403, "API_KEY_PLAN_INACTIVE", :forbidden},
    {404, "SUBSCRIPTION_NOT_FOUND", :forbidden},
    {400, "OPTION_NOT_IN_PLAN", :forbidden},
    {429, "RATE_LIMITED", :rate_limited},
    {429, "QUOTA_LIMITED", :quota},
    {402, "CREDIT_EXHAUSTED", :quota},
    {402, "USAGE_LIMIT_EXCEEDED", :quota},
    {422, "VALIDATION", :bad_request},
    # A code not in the table falls back to the status.
    {403, "SOME_NEW_CODE", :forbidden},
    {500, "SOME_OTHER_CODE", :unknown}
  ]

  test "search maps each result and asks for 5 without decorations" do
    FakeBrave.start(:brave,
      results: fn query ->
        [
          %{title: "Cars: #{query}", url: "https://cars.test/", description: "The RAV4 led."},
          %{title: "No description", url: "https://cars.test/other"}
        ]
      end
    )

    assert Brave.search("bk-1", "best-selling car") ==
             {:ok,
              [
                %{
                  title: "Cars: best-selling car",
                  url: "https://cars.test/",
                  snippet: "The RAV4 led."
                },
                %{title: "No description", url: "https://cars.test/other", snippet: ""}
              ]}

    assert [req] = requests(:brave)
    assert req.method == "GET"
    assert req.path == "/res/v1/web/search"

    assert req.query == %{
             "q" => "best-selling car",
             "count" => "5",
             "text_decorations" => "false"
           }

    assert req.headers["x-subscription-token"] == "bk-1"
    assert req.headers["accept"] == "application/json"
  end

  test "an answer without web results is an empty list" do
    FakeBrave.start(:brave, results: fn _query -> [] end)
    assert Brave.search("bk-1", "qqqq zzzz") == {:ok, []}
  end

  test "Brave's error code decides the kind" do
    FakeBrave.start(:brave,
      keys: Map.new(@codes, fn {status, code, _} -> {code, {status, code}} end)
    )

    for {status, code, kind} <- @codes do
      assert {:error,
              %ProviderError{provider: :brave, kind: ^kind, status: ^status, detail: detail}} =
               Brave.search(code, "q")

      assert detail == "#{code}: Refused by the fake Brave."
    end

    assert {:error, e} = Brave.search("SUBSCRIPTION_TOKEN_INVALID", "q")
    assert ProviderError.message(e) == "Brave Search rejected the key. Update it in Settings."
  end

  # The random part keeps searches limited together from retrying together.
  test "RATE_LIMITED waits 1 to 3 s, then tries again" do
    FakeBrave.start(:brave, rate_limit_once: true)
    started = System.monotonic_time(:millisecond)

    assert {:ok, [_]} = Brave.search("bk-1", "q", deadline: started + 20_000)
    assert [first, second] = requests(:brave)
    assert (second.at - first.at) in 1_000..3_499
  end

  # The fake allows one search a second, like Brave's low plans.
  test "ten searches at once get through the limit of one a second" do
    FakeBrave.start(:brave, one_per_second: true)
    deadline = System.monotonic_time(:millisecond) + 60_000

    results =
      1..10
      |> Enum.map(&Task.async(fn -> Brave.search("bk-1", "q#{&1}", deadline: deadline) end))
      |> Task.await_many(70_000)

    assert Enum.count(results, &match?({:ok, _}, &1)) >= 8
  end

  test "without a deadline RATE_LIMITED is returned at once" do
    FakeBrave.start(:brave, rate_limit_once: true)

    assert {:error, %ProviderError{provider: :brave, kind: :rate_limited, status: 429}} =
             Brave.search("bk-1", "q")

    assert [_] = requests(:brave)
  end

  # The wait and the request after it must fit before the deadline.
  test "with 8 s or less to go RATE_LIMITED is returned at once" do
    FakeBrave.start(:brave, rate_limit_once: true)
    deadline = System.monotonic_time(:millisecond) + 8_000

    assert {:error, %ProviderError{kind: :rate_limited}} =
             Brave.search("bk-1", "q", deadline: deadline)

    assert [_] = requests(:brave)
  end

  # A 429 without Brave's code may be a proxy's: nothing says when to retry.
  test "a 429 without an error code is :rate_limited after one request, even with a deadline" do
    FakeBrave.start(:brave, keys: %{"bk-1" => {429, "Too many requests"}})
    deadline = System.monotonic_time(:millisecond) + 60_000

    assert {:error, %ProviderError{provider: :brave, kind: :rate_limited, status: 429}} =
             Brave.search("bk-1", "q", deadline: deadline)

    assert [_] = requests(:brave)
  end

  test "an HTML error page is :unknown with its status" do
    FakeBrave.start(:brave, keys: %{"bk-1" => {502, "<html><body>Bad gateway</body></html>"}})

    assert {:error, %ProviderError{provider: :brave, kind: :unknown, status: 502}} =
             Brave.search("bk-1", "q")

    assert [_] = requests(:brave)
  end

  # Req keeps every header but authorization on a redirect to another
  # origin, so the key would go along.
  test "a redirect isn't followed: it is an error with its status" do
    FakeBrave.start(:brave, keys: %{"bk-1" => {308, ""}})

    assert {:error, %ProviderError{provider: :brave, status: 308}} = Brave.search("bk-1", "q")
    assert [_] = requests(:brave)
  end

  # Brave refuses a q of more than 50 words.
  test "a query of more than 50 words is sent as its first 50" do
    FakeBrave.start(:brave, [])
    words = for n <- 1..60, do: "w#{n}"

    assert {:ok, _} = Brave.search("bk-1", Enum.join(words, " \n "))
    assert [%{query: %{"q" => q}}] = requests(:brave)
    assert q == words |> Enum.take(50) |> Enum.join(" ")
  end

  test "check_key asks for one result and never waits" do
    FakeBrave.start(:brave, rate_limit_once: true)

    assert {:error, %ProviderError{kind: :rate_limited}} = Brave.check_key("bk-1")
    assert {:ok, :valid} = Brave.check_key("bk-1")

    assert [first, second] = requests(:brave)
    assert first.query["count"] == "1"
    assert second.query["count"] == "1"
  end
end
