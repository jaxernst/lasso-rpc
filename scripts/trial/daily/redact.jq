# Replaces error text that an upstream, a router or a transport wrote in the pinned runner's evidence
# with a JSON-RPC code and a category named here, so no stored field quotes text this repository did
# not write. Scoring needs only whether a request failed, never why, so a rescore of redacted evidence
# gives the same results; reasons that quote an error are rewritten the same way wherever they occur.

def code: if type == "number" then . else null end;

def category($code):
  if $code == 429 or $code == -32005 then "rate_limited"
  elif $code == -32700 then "parse_error"
  elif $code == -32600 then "invalid_request"
  elif $code == -32601 then "method_not_found"
  elif $code == -32602 then "invalid_params"
  elif $code == -32603 then "internal_error"
  elif ($code | type) == "number" and $code <= -32000 and $code >= -32099 then "server_error"
  elif $code == null then "no_code"
  else "provider_error" end;

# Errors the runner writes in its own words, or a bare transport error code, kept as they are.
def own_words:
  test("^(client gave up|client cancelled|proxy closed|HTTP [0-9]{3}: (not JSON|no result))$") or test("^[A-Z][A-Z0-9_]*$");

def text_category:
  if test("timeout|timed out|took too long|aborted"; "i") then "timeout"
  elif test("JSON") then "invalid_json"
  elif test("fetch failed|socket|ECONN|network|unreachable|closed|HTTP request failed"; "i") then "transport"
  else "other" end;

# One error string from a client, the runner's own reads or the proxy, as its code and category.
def redact_error:
  if type != "string" or own_words then .
  elif test("^rpc -?[0-9]+: ") then capture("^rpc (?<c>-?[0-9]+): ") | "rpc \(.c) (\(category(.c | tonumber)))"
  elif test("^[A-Za-z_]+: -?[0-9]+ ") then capture("^(?<m>[A-Za-z_]+): (?<c>-?[0-9]+) ") | "\(.m): \(.c) (\(category(.c | tonumber)))"
  else "error text withheld (\(text_category))" end;

# A stop or eligibility reason: the runner's own reasons stay, quoted errors are redacted.
def redact_reason:
  if type != "string" then .
  elif startswith("could not read upstream heads: ") then "could not read upstream heads: " + (.[31:] | redact_reason)
  elif startswith("an upstream returned no usable head") then "an upstream returned no usable head"
  elif test("^chain id ") then (if test("^chain id 0x[0-9a-fA-F]+$") then . else "chain id that is not hex" end)
  elif test("^(no usable head|dispatch budget of [0-9]+ spent|upstream [a-z0-9]+ asked (to slow down [0-9]+ times|for a [0-9.]+ s pause)|hold file .* appeared)$") then .
  else redact_error end;

# [original, rewritten] for every reason in a summary or provenance that quotes an error.
def reason_pairs:
  [(.stopReason, (.upstreams // [])[].reason) | select(type == "string" and . != "") | [., redact_reason] | select(.[0] != .[1])];

def rewrite($pairs):
  walk(if type == "string" then reduce $pairs[] as $p (.; split($p[0]) | join($p[1])) else . end);

def redact_calls:
  (if .rpcError then .rpcError = (.rpcError.code | code) as $c | {code: $c, category: (if .rateLimited then "rate_limited" else category($c) end)} else . end)
  | (if .error then .error |= redact_error else . end)
  | (if .replyError then .replyError |= redact_error else . end);

def redact_requests:
  if .requests then .requests |= map(if .error then .error |= redact_error else . end) else . end;

def redact_references:
  if .answers then .answers |= map(if type == "object" and .error then .error |= redact_error else . end) else . end;

def redact_throttles:
  .body = {
    code: (.body | (try fromjson catch null) | if type == "object" and (.error | type) == "object" then (.error.code | code) else null end),
    category: "rate_limited"
  };

def redact_outcomes: .;
