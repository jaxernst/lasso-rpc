// Verdicts for trial runs. A check is one claim evaluated on one scenario, candidate and repeat.
// A qualification spec declares the evidence a claim needs; qualify() says whether the checks
// cover it and whether any required check failed. Without a spec the run is exploratory: its
// checks are reported, but nothing is qualified.
//
// spec = { required: [{ scenario, candidates: [...], arms: [...], repeats, checks: [ids] }] }
// Every candidate must carry every listed check on every repeat 1..repeats. An arm is a
// comparison candidate: it needs at least one applicable check on each repeat, and its own
// results do not fail the claim. Check ids from the workload scorer start with "workload.".

export const STATUS = Object.freeze({ passed: "passed", failed: "failed", incomplete: "incomplete", exploratory: "exploratory" });
const CHECK_STATUSES = [STATUS.passed, STATUS.failed, STATUS.incomplete];

const text = (v, name) => {
  if (typeof v !== "string" || !v) throw new TypeError(`${name} must be a non-empty string`);
  return v;
};
const positiveInt = (v, name) => {
  if (!Number.isInteger(v) || v < 1) throw new TypeError(`${name} must be a positive integer`);
  return v;
};
const names = (v, name, allowEmpty = false) => {
  if (!Array.isArray(v) || (!allowEmpty && !v.length)) throw new TypeError(`${name} must be a ${allowEmpty ? "" : "non-empty "}array`);
  return v.map((x, i) => text(x, `${name}[${i}]`));
};

// A check that does not apply to the data it saw can only be incomplete.
export function check({ id, claim, scenario, candidate, repeat, applicable, status, observed = null, bar = null, detail = null }) {
  if (typeof applicable !== "boolean") throw new TypeError("applicable must be a boolean");
  if (!CHECK_STATUSES.includes(status)) throw new TypeError(`status must be one of ${CHECK_STATUSES.join(", ")}`);
  if (!applicable && status !== STATUS.incomplete) throw new TypeError(`check ${id} does not apply, so it can only be incomplete`);
  return {
    id: text(id, "id"), claim: text(claim, "claim"), scenario: text(scenario, "scenario"), candidate: text(candidate, "candidate"),
    repeat: positiveInt(repeat, "repeat"), applicable, status, observed, bar, detail,
  };
}

function validateSpec(spec) {
  if (!Array.isArray(spec?.required)) throw new TypeError("spec.required must be an array");
  return spec.required.map((r, i) => ({
    scenario: text(r.scenario, `required[${i}].scenario`),
    candidates: names(r.candidates, `required[${i}].candidates`),
    arms: names(r.arms ?? [], `required[${i}].arms`, true),
    repeats: positiveInt(r.repeats, `required[${i}].repeats`),
    checks: names(r.checks, `required[${i}].checks`),
  }));
}

const decisive = (c) => c.applicable && c.status !== STATUS.incomplete;
const why = (found) => (found.length ? found.map((c) => c.detail ?? "not applicable").join("; ") : "no check");

export function qualify(spec, checks) {
  const all = checks.map(check);
  if (!spec) return { status: STATUS.exploratory, missing: [], failed: all.filter((c) => c.status === STATUS.failed), checks: all };
  const missing = [], failed = [];
  let applicable = 0;
  for (const req of validateSpec(spec)) {
    const at = (candidate, repeat) => all.filter((c) => c.scenario === req.scenario && c.candidate === candidate && c.repeat === repeat);
    for (let repeat = 1; repeat <= req.repeats; repeat++) {
      for (const candidate of req.candidates) {
        for (const id of req.checks) {
          const found = at(candidate, repeat).filter((c) => c.id === id);
          const counted = found.filter(decisive);
          applicable += counted.length;
          if (!counted.length) missing.push({ scenario: req.scenario, candidate, repeat, check: id, reason: why(found) });
          failed.push(...counted.filter((c) => c.status === STATUS.failed));
        }
      }
      for (const arm of req.arms) {
        if (!at(arm, repeat).some(decisive)) missing.push({ scenario: req.scenario, candidate: arm, repeat, arm: true, reason: why(at(arm, repeat)) });
      }
    }
  }
  if (!applicable) missing.push({ reason: "no applicable required checks" });
  const status = failed.length ? STATUS.failed : missing.length ? STATUS.incomplete : STATUS.passed;
  return { status, missing, failed, checks: all };
}
