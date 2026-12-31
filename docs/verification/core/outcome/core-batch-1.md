# core-batch-1

- `core-batch-1` A batch at the default limit of 100 loses no call to waiting while its provider is quick enough to finish it in 8 seconds; a larger batch is refused whole with the limit in the error, and a client's queued calls are not sent once it disconnects.

## Driving recipe

Send batches of 50 and 100 balance reads over HTTP with 100 ms answers and over
WebSocket with 50 ms answers. Check that every item returns a result in request
order, although the 100-item batch takes longer than the method's own deadline.
Send one item over the limit, at the default limit and at a configured one.
Check for one `-32600` error that gives the limit, under status 400 over HTTP.
Hold every running item of a 100-item batch, disconnect the client, and check
that no further item reaches the provider.
