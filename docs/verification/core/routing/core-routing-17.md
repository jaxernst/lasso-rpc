# core-routing-17

- `core-routing-17` A route whose last reported block at the current height differs from the block two other routes agree on is read last for that height, and a later height-only answer from it does not clear that, while it does not carry the old block's hash to a new height. The evidence expires with the route's freshness window, after which the route returns to strategy order.

[Area and shared preconditions](README.md).

Guard: `harness/test/same_height_confirmation_test.exs` uses real HTTP RPC and owned fixture upstreams whose headers and block numbers the test sets.

## Driving it through surfaces

Configure an owned file profile with three fixture upstreams under `priority`, the first of them the minority.

- Report block `a` at height 10000 from the second and third upstreams and block `b` at the same height from the first. A read at 10000 goes to the second upstream. Have the first upstream answer `eth_blockNumber` with 10000; the next read still goes to the second. With a 1 s probe interval, refresh the majority's headers halfway through the 3 s window and send nothing more from the first; after the window the read goes to the first upstream again.
- With the same branches, have the first upstream answer `eth_blockNumber` with 10001 and the others report a header at 10001. A read at 10001 goes to the first upstream.

The oracle is which upstream receives each read.
