#!/usr/bin/env python3
"""
Adds a new build to the AltStore source (altstore.json) and records which upstream commit it came from
(last-build.json). Run by the build workflow after the IPA is uploaded to a GitHub release.

    python3 scripts/update_source.py \
        --version 0.1.0.12 --build 12 --sha <upstream commit> \
        --url https://github.com/<owner>/<repo>/releases/download/v0.1.0.12/PhoneBox.ipa \
        --size 1234567 --info-plist Info.json --notes "What changed"

Only the Python standard library is used.
"""
import argparse
import json
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SOURCE = ROOT / "altstore.json"
STATE = ROOT / "last-build.json"
KEEP_VERSIONS = 10  # older entries are dropped from the feed (their releases stay on GitHub)


def main() -> None:
    p = argparse.ArgumentParser()
    p.add_argument("--version", required=True)
    p.add_argument("--build", required=True)
    p.add_argument("--sha", required=True)
    p.add_argument("--url", required=True)
    p.add_argument("--size", required=True, type=int)
    p.add_argument("--info-plist", required=True, help="the built app's Info.plist converted to JSON")
    p.add_argument("--notes", default="")
    p.add_argument("--patches", default="", help="hash of patches/ and the patch script this build used")
    a = p.parse_args()

    info = json.loads(Path(a.info_plist).read_text(encoding="utf-8"))
    source = json.loads(SOURCE.read_text(encoding="utf-8"))
    app = source["apps"][0]

    # AltStore 2 checks that the source lists the same privacy prompts the app has, so take them from the build.
    privacy = {k: v for k, v in sorted(info.items()) if k.startswith("NS") and k.endswith("UsageDescription")}
    app["bundleIdentifier"] = info.get("CFBundleIdentifier", app["bundleIdentifier"])
    app["appPermissions"] = {"entitlements": [], "privacy": privacy}

    date = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    entry = {
        "version": a.version,
        "buildVersion": a.build,
        "date": date,
        "localizedDescription": a.notes.strip() or f"Built from PhoneBox commit {a.sha[:7]}.",
        "downloadURL": a.url,
        "size": a.size,
        "minOSVersion": info.get("MinimumOSVersion", "15.0"),
    }
    versions = [v for v in app.get("versions", []) if v.get("version") != a.version]
    app["versions"] = ([entry] + versions)[:KEEP_VERSIONS]

    # AltStore Classic (1.x) reads these older top-level fields instead of "versions".
    app["version"] = entry["version"]
    app["versionDate"] = date
    app["versionDescription"] = entry["localizedDescription"]
    app["downloadURL"] = entry["downloadURL"]
    app["size"] = entry["size"]

    SOURCE.write_text(json.dumps(source, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    state = {"upstreamCommit": a.sha, "patches": a.patches, "version": a.version, "date": date}
    STATE.write_text(json.dumps(state, indent=2) + "\n", encoding="utf-8")
    print(f"altstore.json now offers {a.version} ({a.url})")


if __name__ == "__main__":
    main()
