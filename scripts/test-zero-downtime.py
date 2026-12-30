#!/usr/bin/env python3
"""Zero-downtime check: request poll and result continuously and count errors.

  scripts/test-zero-downtime.py           restart poll and result while requesting them
  scripts/test-zero-downtime.py --watch   only request them (update with deploy.sh in
                                          another terminal), Ctrl+C to stop
"""

import argparse
import subprocess
import sys
import threading
import time
from urllib.error import HTTPError
from urllib.request import urlopen

NAMESPACE = "bernstein"
APPS = ["poll", "result"]
WORKERS = 5
INTERVAL = 0.2


def kubectl(*args):
    return subprocess.run(
        ["kubectl", "-n", NAMESPACE, *args],
        check=True, capture_output=True, text=True,
    ).stdout.strip()


def public_url(app):
    ip = kubectl("get", "service", app,
                 "-o", "jsonpath={.status.loadBalancer.ingress[0].ip}")
    if not ip:
        sys.exit(f"{app} has no public IP yet (kubectl get services -n {NAMESPACE})")
    return f"http://{ip}/"


class Counter:
    def __init__(self):
        self.ok = 0
        self.failed = 0
        self.lock = threading.Lock()


def request_loop(app, url, counter, stop):
    while not stop.is_set():
        error = None
        try:
            with urlopen(url, timeout=10) as response:
                if response.status != 200:
                    error = f"HTTP {response.status}"
        except HTTPError as exc:
            error = f"HTTP {exc.code}"
        except Exception as exc:
            error = str(exc)

        with counter.lock:
            if error:
                counter.failed += 1
            else:
                counter.ok += 1
        if error:
            print(f"{time.strftime('%H:%M:%S')} {app} REQUEST FAILED: {error}", flush=True)

        stop.wait(INTERVAL)


def status_line(counters):
    return "  ".join(f"{app}: {c.ok} ok / {c.failed} failed" for app, c in counters.items())


def summary(counters, rollouts_ok):
    print("\n=== SUMMARY ===")
    passed = rollouts_ok
    for app, c in counters.items():
        total = c.ok + c.failed
        print(f"{app:7} requests: {total:5}   ok: {c.ok:5}   failed: {c.failed}")
        passed = passed and total > 0 and c.failed == 0
    print("RESULT:", "PASS" if passed else "FAIL")
    return passed


def main():
    parser = argparse.ArgumentParser(description="Zero-downtime check for poll and result.")
    parser.add_argument("--watch", action="store_true",
                        help="only send requests (run deploy.sh in another terminal), Ctrl+C to stop")
    args = parser.parse_args()

    urls = {app: public_url(app) for app in APPS}
    counters = {app: Counter() for app in APPS}
    stop = threading.Event()

    for app, url in urls.items():
        print(f"{app}: {url}")
    for app, url in urls.items():
        for _ in range(WORKERS):
            threading.Thread(target=request_loop, args=(app, url, counters[app], stop),
                             daemon=True).start()

    rollouts_ok = True
    try:
        if args.watch:
            print("Watching. Run ./scripts/deploy.sh in another terminal, "
                  "then Ctrl+C once the rollout is finished.\n")
            while True:
                time.sleep(5)
                print(f"{time.strftime('%H:%M:%S')} {status_line(counters)}", flush=True)
        else:
            time.sleep(2)
            for app in APPS:
                print(f"\nRestarting {app}...")
                kubectl("rollout", "restart", f"deployment/{app}")
                subprocess.run(["kubectl", "-n", NAMESPACE, "rollout", "status",
                                f"deployment/{app}", "--timeout=180s"], check=True)
            print("\nRollouts finished, requesting 15 more seconds...")
            time.sleep(15)
    except KeyboardInterrupt:
        pass
    except subprocess.CalledProcessError as error:
        print(f"Rollout failed: {error}")
        rollouts_ok = False
    finally:
        stop.set()

    sys.exit(0 if summary(counters, rollouts_ok) else 1)


if __name__ == "__main__":
    main()
