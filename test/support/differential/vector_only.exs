# Constructors of the request machine that no scored scenario reaches, by the reason none does.
# Step vectors in test/lasso_core reach each one. An open position is written `:_`. The reach
# check fails when the scored runs reach a listed constructor, so a scenario added for one
# retires its entry.
[
  {"no scored scenario sends a method the profile disallows, an invalid payload or a pin the profile lacks",
   [
     {:observation, {:method, :disallowed}},
     {:command, :refuse_method},
     {:observation, {:payload, :invalid}},
     {:command, :refuse_payload},
     {:command, {:refuse_pin, :not_found}}
   ]},
  {"no scored scenario reads a block that local publication serves or refuses",
   [
     {:observation, {:local, :served, :ok}},
     {:command, :serve_local},
     {:observation, {:local, :error}},
     {:command, :return_local_error}
   ]},
  {"no scored scenario closes a request at an openness read before its first send",
   [
     {:observation, {:route_captured, :caller_abandoned}},
     {:observation, {:route_captured, :deadline_exhausted}},
     {:observation, {:payload, :ok, :caller_abandoned}},
     {:observation, {:payload, :ok, :deadline_exhausted}},
     {:observation, {:local, :continue, :caller_abandoned}},
     {:observation, {:local, :continue, :deadline_exhausted}},
     {:observation, {:local, :served, :caller_abandoned}},
     {:observation, {:local, :served, :deadline_exhausted}},
     {:observation, {:local, :closed, :caller_abandoned}},
     {:observation, {:local, :closed, :deadline_exhausted}},
     {:observation, {:selected, :some, :caller_abandoned}},
     {:observation, {:selected, :some, :deadline_exhausted}},
     {:observation, {:selected, :none, :caller_abandoned}},
     {:observation, {:selected, :none, :deadline_exhausted}},
     {:command, {:selection_bounded, :some}},
     {:command, {:selection_bounded, :none}},
     {:command, {:close, :caller_abandoned}}
   ]},
  {"no scored scenario abandons the caller between two candidates",
   [
     {:observation, {:next, :caller_abandoned}}
   ]},
  {"no scored scenario changes the routing configuration while a request walks its candidates",
   [
     {:observation, {:selected, :stale, :ok}},
     {:observation, {:selected, :stale, :caller_abandoned}},
     {:observation, {:selected, :stale, :deadline_exhausted}},
     {:observation, {:popped_none, :some, :stale}},
     {:observation, {:popped_none, :none, :stale}}
   ]},
  {"no scored request finds every remaining candidate known to refuse its method",
   [
     {:observation, {:rest_refused, true}}
   ]},
  {"no scored attempt times out in its transport",
   [
     {:observation, {:attempted, :_, :indeterminate, true, true, true, :_, :_, :_}},
     {:observation, {:attempted, :_, :indeterminate, true, true, false, :_, :_, :_}},
     {:observation, {:attempted, :_, :indeterminate, true, false, true, :_, :_, :_}},
     {:observation, {:attempted, :_, :indeterminate, true, false, false, :_, :_, :_}}
   ]},
  {"no scored attempt that may not be replayed ends without knowing whether it was sent",
   [
     {:observation, {:attempted, :_, :indeterminate, false, false, true, :_, :_, :_}},
     {:observation, {:attempted, :_, :indeterminate, false, false, false, :_, :_, :_}}
   ]},
  {"no scored attempt is cancelled before it is sent",
   [
     {:observation, {:attempted, :_, :not_dispatched, false, false, true, :_, :_, :_}},
     {:observation, {:attempted, :_, :not_dispatched, false, false, false, :_, :_, :_}}
   ]},
  {"no scored sent attempt that may fall back follows an answer a head policy retried",
   [
     {:observation, {:attempted, :_, :indeterminate, false, true, true, :_, :_, :_}},
     {:observation, {:attempted, :_, :dispatched, false, true, true, :_, :_, :_}}
   ]},
  {"no scored head policy refuses an answer outright",
   [
     {:observation, {:qualified, :error}}
   ]},
  {"no scored range refusal leaves the upstream limit unlearned",
   [
     {:observation, {:upstream_limit, false}}
   ]},
  {"no scored fallback follows a capability refusal",
   [
     {:command, {:fallback, :capability_refusal}}
   ]},
  {"no scored claim audit is denied its peer by budget, deadline, an empty pool or a spent extra send",
   [
     {:observation, {:peer, :none}},
     {:command, {:claim_denied, :dispatch_budget_denied}},
     {:command, {:claim_denied, :deadline_denied}},
     {:command, {:claim_denied, :no_peer}},
     {:command, {:claim_denied, :extra_send_spent}}
   ]},
  {"no scored missing-block recovery is closed before it starts, loses its original or has no alternate",
   [
     {:observation, {:missing_declined, :caller_abandoned}},
     {:observation, {:missing_declined, :deadline_exhausted}},
     {:command, {:missing_closed, :caller_abandoned}},
     {:command, {:missing_closed, :deadline_exhausted}},
     {:observation, {:original_held, false}},
     {:command, :abandon_original},
     {:command, {:return_original, :alternate_failed}},
     {:command, {:return_original, :alternate_unavailable}}
   ]}
]
