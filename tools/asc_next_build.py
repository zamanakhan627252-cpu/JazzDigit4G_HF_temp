#!/usr/bin/env python3
"""Print the next App Store Connect build number for a bundle id.

Used by the iOS release workflow: fixed build numbers collide with builds
uploaded outside this branch, so ask App Store Connect what the highest one is
and go one above it.

Requires: pyjwt[crypto], requests.
"""
import argparse
import sys
import time

import jwt
import requests

API = "https://api.appstoreconnect.apple.com/v1"


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--key-id", required=True)
    ap.add_argument("--issuer", required=True)
    ap.add_argument("--key-path", required=True)
    ap.add_argument("--bundle", required=True)
    args = ap.parse_args()

    with open(args.key_path) as fh:
        key = fh.read()

    def headers():
        now = int(time.time())
        token = jwt.encode(
            {"iss": args.issuer, "iat": now, "exp": now + 600,
             "aud": "appstoreconnect-v1"},
            key, algorithm="ES256", headers={"kid": args.key_id})
        return {"Authorization": f"Bearer {token}"}

    apps = requests.get(f"{API}/apps",
                        params={"filter[bundleId]": args.bundle},
                        headers=headers(), timeout=30).json()
    if not apps.get("data"):
        print(f"no app for bundle {args.bundle}", file=sys.stderr)
        return 1
    app_id = apps["data"][0]["id"]

    builds = requests.get(f"{API}/builds",
                          params={"filter[app]": app_id, "limit": 200},
                          headers=headers(), timeout=30).json()
    # Earlier releases used a 12-digit timestamp-style build number
    # (YYYYMMDDHHMM), which made TestFlight jump from 194 to 202612141338.
    # Ignore those legacy timestamp builds and continue the normal short
    # sequential build numbering (194, 195, ..., 200 -> 201).
    numbers = []
    for b in builds.get("data", []):
        raw = str(b["attributes"]["version"])
        if raw.isdigit() and len(raw) <= 6:
            numbers.append(int(raw))
    print((max(numbers) if numbers else 0) + 1)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
