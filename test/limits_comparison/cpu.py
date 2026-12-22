#!/usr/bin/env python3
"""Samples the runner's CPU and memory every 5 seconds into DIR/cpu.jsonl until killed."""

import json
import os
import sys
import time


def cpu_times():
    with open("/proc/stat") as handle:
        fields = [int(v) for v in handle.readline().split()[1:]]
    idle = fields[3] + fields[4]
    return sum(fields), idle


def memory_mib():
    info = {}
    with open("/proc/meminfo") as handle:
        for line in handle:
            key, value = line.split(":", 1)
            info[key] = int(value.split()[0]) / 1024
    return info["MemTotal"], info["MemTotal"] - info["MemAvailable"]


def main(directory):
    os.makedirs(directory, exist_ok=True)
    cores = os.cpu_count()
    total, idle = cpu_times()
    with open(os.path.join(directory, "cpu.jsonl"), "a") as out:
        while True:
            time.sleep(5)
            new_total, new_idle = cpu_times()
            span = new_total - total
            busy = 100.0 * (span - (new_idle - idle)) / span if span else 0.0
            total, idle = new_total, new_idle
            mem_total, mem_used = memory_mib()
            out.write(json.dumps({
                "at_ms": int(time.time() * 1000),
                "cores": cores,
                "busy_pct": round(busy, 2),
                "load1": os.getloadavg()[0],
                "mem_total_mib": round(mem_total),
                "mem_used_mib": round(mem_used),
            }) + "\n")
            out.flush()


if __name__ == "__main__":
    main(sys.argv[1])
