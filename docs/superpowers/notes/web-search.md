# Web search: the hikari proxy and Brave Search

The facts web search is built on. The hikari proxy was probed live with the
owner's token, never printed, on 2026-12-20 and again on 2026-12-21. Brave
Search hasn't been called with a real key yet: its facts come from Brave's
official API reference and authentication guide, and one call with a
made-up key. Addresses and tokens here are placeholders.

## Tavily-hikari proxy (MCP)

Probed on 2026-12-20:

- **Endpoint:** `https://your-hikari-proxy.example/mcp` with
  `Authorization: Bearer <token>`. It is the same token as the
  `TAVILY_HIKARI_TOKEN` environment variable.
- **Server version:** it reports itself as `tavily-mcp 0.2.0` and speaks
  protocol `2025-06-18`. It replies with SSE (`text/event-stream`) even for
  single responses.
- **Stateless calls work:** it accepts a request in the new stateless style
  (no `initialize`, no session) for `tools/call` and answers it.
  `server/discover` returns 404 with JSON-RPC `-32601`.
- **Errors and teardown:** a bad token gets 401 with
  `{"error":"invalid or disabled token"}`, and a missing token gets
  `{"error":"missing token"}`. `DELETE` of a session returns 400.
- **`tavily_search`:** `query` is required. Options include `max_results`
  (default 5), `search_depth` (`basic`, `advanced`, `fast`, `ultra-fast`),
  `topic`, `time_range` and `include_answer`. The result is
  `content[0].text`, a JSON string of
  `{query, answer, results: [{url, title, score, content}], …}`, plus
  `structuredContent`.

Seen during the build, on 2026-12-21:

- The proxy accepted `Iexcat.Mcp`'s stateless `tools/list`, so the client
  cached the modern protocol for it.
- A search answered in about 1.7 s, with an answer and 5 results. The SSE
  stream closes after the response.
- `include_answer: "basic"` costs no extra credit. Tavily's credit guide
  prices a search by its depth only: a basic search is 1 credit, and the
  proxy reported that search as `usage.credits` 1.
- The live `:tavily_mcp` test (`test/iexcat/searches/live_test.exs`) passed
  through the proxy: `Iexcat.Searches.Runner` returned a Tavily digest with
  an answer and numbered results.

## The MCP protocol

From the MCP specification at modelcontextprotocol.io:

- **Latest revision (2026-07-28):** it removed `initialize` and sessions.
  Every POST carries the `MCP-Protocol-Version` and `Mcp-Method` headers,
  plus `Mcp-Name` for `tools/call`, and `params._meta` with the protocol
  version, client info and client capabilities.
- **Supporting both versions:** a client that speaks both sends a request in
  the new style first. If it gets a 4xx without a recognized new-style error
  (`-32020`, `-32021`, `-32022`, or 404 with `-32601`), it falls back to the
  older `initialize` plus `Mcp-Session-Id` flow, and it caches which version
  each server speaks. `Iexcat.Mcp` works this way, except that 401, 402,
  403 and 429 are returned as errors without a fallback (see its
  moduledoc).

## Brave Search

From Brave's official API reference and authentication guide:

- **Request:** `GET https://api.search.brave.com/res/v1/web/search?q=…&count=…`,
  with a maximum count of 20 and the key in the `X-Subscription-Token`
  header. Results are in `web.results[]` as
  `{title, url, description, extra_snippets?}`.
- **Error codes:**

  | Status | `error.code` | Meaning |
  |---|---|---|
  | 422 | `SUBSCRIPTION_TOKEN_INVALID` | The key doesn't exist or was deleted |
  | 422 | `VALIDATION` | The key header is missing, or a parameter is invalid |
  | 403 | `SUBSCRIPTION_TOKEN_INACTIVE`, `SUBSCRIPTION_TOKEN_DEACTIVATED`, `API_KEY_EXPIRED` | The key is paused, suspended or expired |
  | 403 | `API_KEY_NOT_GRANTED`, `API_KEY_PLAN_INACTIVE` | The key wasn't given this API, or its plan ended |
  | 404 | `SUBSCRIPTION_NOT_FOUND` | No plan |
  | 400 | `OPTION_NOT_IN_PLAN` | Option not in the plan |
  | 429 | `RATE_LIMITED` | Per-second limit, which resets in about 1 s |
  | 429 | `QUOTA_LIMITED` | Monthly quota used up |
  | 402 | `CREDIT_EXHAUSTED` | Out of credit |

  `USAGE_LIMIT_EXCEEDED` also occurs, and the API reference lists a few more
  codes. `Iexcat.Providers.Brave` maps each code to a kind; any other code
  falls back to `Iexcat.ProviderError`'s status rules.
- **Rate limits:** only `RATE_LIMITED` is worth retrying, after the first
  value of `X-RateLimit-Reset`, in seconds. The header is comma-separated,
  for example `1, 1419704`: the per-second window comes first and the
  monthly one second. There is no `Retry-After` header. A key calls each API
  on one of the organization's plans and gets that plan's rate limits and
  credits, so another key on the same plan doesn't help.
- **Billing:** only successful requests are billed.

Seen on 2026-12-21 with a made-up key: 422 with `SUBSCRIPTION_TOKEN_INVALID`
("The provided subscription token is invalid."), which iexcat reads as a
rejected key (`:auth`).

## Connection pool

Req (0.7.5) uses Finch (0.25.0), whose default pool holds 50 HTTP/1
connections per scheme, host and port (`deps/finch/lib/finch.ex`,
`deps/req/lib/req/finch.ex`). A request beyond that waits up to
`pool_timeout`, 5 s by default, and then raises
(`deps/finch/lib/finch/http1/pool.ex`). The search runner counts that raise
as the provider's failure, so past 50 searches at once to one proxy, Brave
is still tried when it is set up.

## Not seen yet

- a successful Brave search: no real key yet, so the live `:brave` test
  hasn't run;
- the older `initialize` flow against a real server: the hikari proxy took
  the stateless request each time it was probed, so only the offline tests
  cover it.
