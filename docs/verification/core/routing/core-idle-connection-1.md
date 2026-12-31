# core-idle-connection-1

- `core-idle-connection-1` Requests to an HTTP upstream reuse its open connections while each has been idle for no more than 2 seconds. Lasso sends nothing on a connection that has been idle longer: it closes that one and sends the request on a new connection, so an upstream that drops connections idle past 2 seconds does not lose the request.

[Area and shared preconditions](README.md).

Guard: `harness/test/upstream_idle_connection_test.exs` uses real HTTP RPC and an owned upstream that numbers its connections.

## Driving it through surfaces

Configure one upstream that answers reads and stops answering on a connection idle for more than 2.2 seconds: a request that arrives later closes the connection unanswered.

- Read once, wait 2.4 seconds and read again. The second read succeeds on a new connection, and no request arrives on an expired one.
- Read eight times in quick succession. The reads succeed on fewer than eight connections.

The oracle is the client replies and the connection number the upstream records for each request.
