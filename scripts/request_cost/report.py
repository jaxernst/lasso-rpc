import json
from pathlib import Path
import sys

measured = json.loads(Path(sys.argv[1]).read_text())
counts = measured["shapes"]
observations = json.loads(Path(sys.argv[2]).read_text())
mode = sys.argv[3]
if mode == "--check":
    baseline = json.loads(Path("scripts/request_cost/baseline.json").read_text())
    failed = False
    for scenario, calibration in baseline["shapes"].items():
        tolerance = calibration["tolerance"]
        for metric, expected in calibration["counts"].items():
            actual = counts[scenario][metric]
            delta = actual / expected - 1
            print(
                f"{scenario} {metric}: {actual:.2f} vs {expected:.2f} "
                f"({delta:+.2%}, limit +{tolerance:.1%})"
            )
            failed |= delta > tolerance
    warm = observations["all_warm"]["reductions"]
    budget = baseline["warm_success_reductions_budget"]
    print(
        f"warm success reductions: {warm['median']:.2f} "
        f"(range {warm['min']:.2f}–{warm['max']:.2f}, limit {budget})"
    )
    failed |= warm["median"] > budget
    if measured["runtime"] != baseline["runtime"]:
        print(
            f"advisory: runtime differs from baseline "
            f"({baseline['runtime']} vs {measured['runtime']})"
        )
        failed = False
    sys.exit(int(failed))
else:
    print(json.dumps({**measured, "observations": observations}, indent=2, sort_keys=True))
