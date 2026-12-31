# core-failover-14

- `core-failover-14` With `hedge_after_ms` set, a replay-safe read whose provider has not answered within that wait is also sent once to one other ready provider. The first usable answer is returned, the other attempt is cancelled without counting for or against its provider, and a failed hedge never ends the read. Without the setting, every upstream gets the requests it always got.

[Area and shared preconditions](README.md).

## Driving it with the harness

Use a priority profile with two or three owned upstreams and `hedge_after_ms: 300`. Hold the
first upstream's reply to `eth_getBalance` and let the second answer. Send `read.json` and
require the second's result after the wait and well before the first attempt's cut, with one
request on each upstream's ledger. Then make the second fail, and require the read to go on.
Repeat each read against new upstreams on a profile without the setting, and compare the
replies and the ledgers.

```bash
curl -sS -i -H 'content-type: application/json' --data @read.json "$RPC/$CHAIN?include_meta=body"
```

The recurring guards are:

```bash
scripts/verify-harness harness/test/hedged_read_test.exs harness/test/hedge_turn_test.exs \
  harness/test/hedge_capacity_test.exs harness/test/hedge_schedule_test.exs
```
