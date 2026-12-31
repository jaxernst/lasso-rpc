# core-failover-15

- `core-failover-15` With `retry_sole_provider` on, a read that the chain's only provider fails in transit or with a 502, 503 or 504 is sent to it once more after a short wait. Sends, other errors, a chain with a second provider and a chain without the option get no repeat.

[Area and shared preconditions](README.md).

Guard: `harness/test/sole_provider_retry_test.exs` uses real HTTP RPC and owned fixture upstreams, and counts every call each one receives.

## Driving it through surfaces

Configure an owned file profile with one fixture upstream and `retry_sole_provider: true` on the chain.

- Script one 503, or one dropped connection, and then an answer. The read returns the answer after two calls.
- Script only 503s. The read returns the error it returns without the option, after two calls.
- Script a 500, a 404, a 429, a JSON-RPC error with status 200, or a failed `eth_sendRawTransaction`. The upstream gets one call.
- Leave the option out, add a second upstream, give the read less than 125 ms, let the provider's request budget run out or let its circuit open. No upstream gets the same read twice, and the client gets the first error or the second upstream's answer.
- End the caller during the wait. The upstream gets one call.

The oracle is the calls each fixture received for that request.
