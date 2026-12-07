"""Sum per-thread CPU nanoseconds while retaining the final count of exited threads."""
from pathlib import Path
import sys

tasks = Path("/proc") / sys.argv[1] / "task"
last_seen = {}
for _ in sys.stdin:
    for thread in tasks.iterdir():
        try:
            last_seen[thread.name] = int((thread / "schedstat").read_text().split()[0])
        except FileNotFoundError:
            pass
    print(sum(last_seen.values()), flush=True)
