# core-outcome-1

- `core-outcome-1` The host callback receives one body-free terminal Outcome per JSON-RPC request or parsed batch item, and one non-billable Outcome for an HTTP envelope rejected before parsing.

## Driving recipe

Configure a callback that records each Outcome and raises. Send an HTTP success,
an upstream application error, an invalid JSON envelope, and a batch containing
a forwarded read, a local read, and an unsupported method. Send a read and a
subscription error over WebSocket, then disconnect another WebSocket with a read
in flight. Check that each case records the expected terminal Outcome once and
that replies still arrive where the client stays connected. Check operation
identity, batch position, upstream provenance and billable status. Hold the
socket while a WebSocket batch settles and end the batch owner while it still
holds the frame's lease; check each item answers with the `-32000` owner error,
records one non-billable Outcome that keeps its provider, attempts and upstream
kind, and reaches the reply callback once.
