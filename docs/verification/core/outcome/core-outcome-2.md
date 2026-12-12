# core-outcome-2

- `core-outcome-2` A host reply callback rewrites each client reply to an HTTP or WebSocket request or batch item after its Outcome is fixed; a failing or malformed callback delivers results unchanged and errors as a generic error, and leaves Outcomes and upstream sends as they were.

## Driving recipe

Configure a callback that changes one result and one relayed error code. Send a
read and a reverted call over HTTP, as an HTTP batch, over WebSocket and as a
WebSocket batch. Check each reply keeps its id and carries the projected value
and code. Check the callback context names the request id, method, chain,
origin, ingress transport and the three profiles, and gives the producing
provider and whether the reply was relayed, for a success, a relayed error, an
error Lasso normalized from an upstream failure and a local refusal. Repeat
with callbacks that raise, return an unknown shape, a changed upstream result,
an unencodable value or an error with an invalid field: results arrive
unchanged, errors arrive as `Internal error` with their code and no data, one
failure event fires per reply, and the WebSocket stays open. Send non-object
bodies and notifications with the callback set and check it is never called.
Compare Outcomes and upstream sends for the same exchange with no callback, the
projecting callback and the raising callback.
