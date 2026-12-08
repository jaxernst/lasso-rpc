# core-failover-10

- `core-failover-10` When failover ends by serving an earlier upstream's error, such as range advice or a higher-priority read error, the later upstreams' failed responses stop counting against response capacity once the reply is sent, over HTTP or on a WebSocket that stays open. A held error's original body leaves memory before the next upstream answers.

[Area and shared preconditions](README.md).

Guard: `harness/test/held_error_ownership_test.exs` uses real HTTP and WebSocket RPC against owned fixture upstreams.

## Driving it through surfaces

Configure two upstreams under `priority`. Script the first to answer with range advice for `eth_getLogs`, or with an error a provider rule classifies `invalid_params` for `eth_getBalance`, and the second with an unclassified `-32000`. The client must receive the first upstream's error after one send to each. Response bytes charged to upstream admission must return to their value before the request while a client WebSocket that made the request is still open.

For the held body, script the first upstream's range advice with about 1 MB of error data and hold the second upstream's answer. While it is held, response bytes are back at their earlier value and the request process holds no binary of that size.
