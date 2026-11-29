# core-routing-13

- `core-routing-13` A provider `request_budget` below one request per second admits one request, then refuses the next with `-32005` and a `retry_after_ms` near its interval until that interval passes. A `requests_per_second` outside 1/86400 to 1000000, or a `burst` that is not an integer from 1 to 1000000, fails the reload with an error naming that field while the last valid configuration keeps serving.

[Area and shared preconditions](README.md).

Guard: `harness/test/request_budget_test.exs` uses real HTTP RPC and an owned fixture upstream.

## Driving it through surfaces

Configure an owned file profile with one fixture upstream and no peer.

- **core-routing-13.** With `request_budget: {requests_per_second: 0.0833, burst: 1}`, three back-to-back reads through the priority URL must give one result and two `-32005` refusals whose `retry_after_ms` is about 12000, and the next read admitted arrives about 12 s after the first. Replacing the budget with `requests_per_second` of 1/86400 or 1000000, or `burst` of 1 or 1000000, must reload. Replacing it with `requests_per_second` of 0, 1/86401 or 1000001, or `burst` of 0, 1.5 or 1000001, must fail the reload with an error whose path ends in that field, and a read must still be served.
