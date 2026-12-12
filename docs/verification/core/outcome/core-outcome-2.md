# core-outcome-2

- `core-outcome-2` A host reply callback rewrites each client reply to an HTTP or WebSocket request or batch item after its Outcome is fixed; a failing callback delivers results unchanged and errors as a generic error, and leaves Outcomes and upstream sends as they were.

## Driving recipe

Configure a callback that changes one result and one relayed error code. Send a
read and a reverted call over HTTP, as an HTTP batch, over WebSocket and as a
WebSocket batch. Check each reply carries the projected value and code, and
that the callback context names the request id, method, chain, origin, ingress
transport and the three profiles, with the error's provider and source. Repeat
with a raising callback and a malformed one: results arrive unchanged, errors
arrive as `Internal error` with their code and no data, and one failure event
fires per reply. Compare Outcomes and upstream sends for the same exchange with
no callback, the projecting callback and the raising callback.
