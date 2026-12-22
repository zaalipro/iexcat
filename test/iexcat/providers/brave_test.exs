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

  # The first wait is the reset value plus a random part of up to as much
  # again, so searches limited together don't all try again together.
  test "RATE_LIMITED waits the first x-ratelimit-reset value and up to as much again, then tries again" do
    FakeBrave.start(:brave, rate_limit_once: true, reset: "1, 1419704")
    started = System.monotonic_time(:millisecond)

    assert {:ok, [_]} = Brave.search("bk-1", "q", deadline: started + 10_000)
    assert [first, second] = requests(:brave)
    assert (second.at - first.at) in 1_000..2_499
  end

  test "without a deadline RATE_LIMITED is returned at once" do
    FakeBrave.start(:brave, rate_limit_once: true)

    assert {:error, %ProviderError{provider: :brave, kind: :rate_limited, status: 429}} =
             Brave.search("bk-1", "q")

    assert [_] = requests(:brave)
  end

  test "a wait that would end past the deadline isn't taken" do
    FakeBrave.start(:brave, rate_limit_once: true, reset: "1, 1419704")
    deadline = System.monotonic_time(:millisecond) + 500

    assert {:error, %ProviderError{kind: :rate_limited}} =
             Brave.search("bk-1", "q", deadline: deadline)

    assert [_] = requests(:brave)
  end

  # Each wait is the reset value (1 s here) plus a random part of up to
  # reset × 2^attempt: up to 2 s, then 3 s, then 5 s. Retries go on while
  # the wait and 5 s for the request still end before the deadline, so
  # 8.5 s allows one to three of them.
  test "each repeat may wait longer: the random part doubles" do
    FakeBrave.start(:brave, keys: %{"bk-1" => {429, "RATE_LIMITED"}}, reset: "1, 1419704")
    started = System.monotonic_time(:millisecond)

    assert {:error, %ProviderError{kind: :rate_limited}} =
             Brave.search("bk-1", "q", deadline: started + 8_500)

    reqs = requests(:brave)
    assert length(reqs) in 2..4

    gaps = reqs |> Enum.map(& &1.at) |> Enum.chunk_every(2, 1, :discard)

    for {[earlier, later], attempt} <- Enum.with_index(gaps) do
      assert later - earlier >= 1_000
      assert later - earlier < 1_000 * (1 + Integer.pow(2, attempt)) + 500
    end
  end

  # The request after the wait must be able to finish before the deadline.
  test "a retry needs 5 s to spare after its wait" do
    FakeBrave.start(:brave, rate_limit_once: true, reset: "1, 1419704")
    deadline = System.monotonic_time(:millisecond) + 5_500

    assert {:error, %ProviderError{kind: :rate_limited}} =
             Brave.search("bk-1", "q", deadline: deadline)

    assert [_] = requests(:brave)
  end

  # A reset of 0 would otherwise retry at once, again and again, until the deadline.
  test "a reset under a second still waits a second" do
    FakeBrave.start(:brave, rate_limit_once: true, reset: "0, 1419704")
    started = System.monotonic_time(:millisecond)

    assert {:ok, [_]} = Brave.search("bk-1", "q", deadline: started + 10_000)
    assert [first, second] = requests(:brave)
    assert (second.at - first.at) in 1_000..2_499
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

  # Mint would put such a header value, key and all, into its error message.
  test "a key a header can't carry is refused without a request" do
    FakeBrave.start(:brave, [])

    for key <- ["bk-one\ntwo", "bk-café", ""] do
      assert {:error, %ProviderError{provider: :brave, kind: :auth, detail: detail}} =
               Brave.search(key, "q")

      refute detail =~ "bk-"
    end

    assert requests(:brave) == []
  end
end
