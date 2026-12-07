import json
import os
from pathlib import Path
import sys

counts = json.loads(Path(sys.argv[1]).read_text())
mode = sys.argv[2]
if mode == "--check":
    baseline = json.loads(Path("scripts/request_cost/baseline.json").read_text())
    tolerance = baseline["tolerance"]
    failed = tolerance is None
    for scenario, metrics in baseline["counts"].items():
        for metric, expected in metrics.items():
            actual = counts[scenario][metric]
            delta = actual / expected - 1
            print(f"{scenario} {metric}: {actual:.2f} vs {expected:.2f} ({delta:+.2%})")
            if tolerance is not None:
                failed |= delta > tolerance
    if tolerance is None:
        print("Count gate is uncalibrated: observed variation exceeds the 1% cap.", file=sys.stderr)
    sys.exit(int(failed))
elif mode == "--uphill":
    with open(os.environ.get("UPHILL_METRICS", "/dev/stdout"), "a") as output:
        for scenario, metrics in counts.items():
            for metric, value in metrics.items():
                print(f"{metric} {scenario} {round(value)}", file=output)
else:
    print(json.dumps(counts, indent=2, sort_keys=True))
