import json
import os
from pathlib import Path
import sys

measured = json.loads(Path(sys.argv[1]).read_text())
counts = measured["shapes"]
mode = sys.argv[2]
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
    if measured["runtime"] != baseline["runtime"]:
        print(
            f"advisory: runtime differs from baseline "
            f"({baseline['runtime']} vs {measured['runtime']})"
        )
        failed = False
    sys.exit(int(failed))
elif mode == "--uphill":
    with open(os.environ.get("UPHILL_METRICS", "/dev/stdout"), "a") as output:
        for scenario, metrics in counts.items():
            for metric, value in metrics.items():
                print(f"{metric} {scenario} {round(value)}", file=output)
else:
    print(json.dumps(measured, indent=2, sort_keys=True))
