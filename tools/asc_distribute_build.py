#!/usr/bin/env python3
"""Assign a processed TestFlight build to a beta group by name.

Uploaded builds are NOT visible to TestFlight testers until they are added to a
beta group. The release workflow calls this after the upload so the new build
shows up in TestFlight without a manual step in App Store Connect.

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
    ap.add_argument("--version", required=True)
    ap.add_argument("--group", default="Internal")
    ap.add_argument("--wait-seconds", type=int, default=900)
    args = ap.parse_args()

    with open(args.key_path) as fh:
        key = fh.read()

    def headers():
        now = int(time.time())
        token = jwt.encode(
            {"iss": args.issuer, "iat": now, "exp": now + 600,
             "aud": "appstoreconnect-v1"},
            key, algorithm="ES256", headers={"kid": args.key_id})
        return {"Authorization": f"Bearer {token}", "Content-Type": "application/json"}

    apps = requests.get(f"{API}/apps", params={"filter[bundleId]": args.bundle},
                        headers=headers(), timeout=30).json()
    if not apps.get("data"):
        print(f"no app for bundle {args.bundle}", file=sys.stderr)
        return 1
    app_id = apps["data"][0]["id"]

    groups = requests.get(f"{API}/betaGroups", params={"filter[app]": app_id},
                          headers=headers(), timeout=30).json()
    gid = None
    for g in groups.get("data", []):
        if g["attributes"]["name"] == args.group:
            gid = g["id"]
            break
    if not gid:
        print(f"no beta group named {args.group}", file=sys.stderr)
        return 1

    # A freshly uploaded build takes a while to finish processing; poll until it
    # exists and is VALID, then add it to the group.
    deadline = time.time() + args.wait_seconds
    bid = None
    while time.time() < deadline:
        builds = requests.get(
            f"{API}/builds",
            params={"filter[app]": app_id, "filter[version]": args.version},
            headers=headers(), timeout=30).json()
        data = builds.get("data", [])
        if data:
            state = data[0]["attributes"]["processingState"]
            if state == "VALID":
                bid = data[0]["id"]
                break
            print(f"build {args.version} state={state}; waiting")
        else:
            print(f"build {args.version} not listed yet; waiting")
        time.sleep(20)

    if not bid:
        print(f"build {args.version} did not become VALID in time", file=sys.stderr)
        return 1

    r = requests.post(f"{API}/betaGroups/{gid}/relationships/builds",
                      headers=headers(),
                      json={"data": [{"type": "builds", "id": bid}]}, timeout=30)
    if r.status_code not in (200, 204):
        print(f"failed to add build to group: {r.status_code} {r.text[:300]}",
              file=sys.stderr)
        return 1
    print(f"build {args.version} added to TestFlight group '{args.group}'")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
