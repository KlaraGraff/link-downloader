"""Resolve installed App Store profiles and their shared local signing identity."""
import datetime
import hashlib
import plistlib
import re
import subprocess
import sys
from pathlib import Path


def resolve_profile(selector, bundle, team, group):
    roots = ("Developer/Xcode/UserData/Provisioning Profiles", "MobileDevice/Provisioning Profiles")
    matches = []
    for root in roots:
        for path in (Path.home() / "Library" / root).glob("*.mobileprovision"):
            result = subprocess.run(["security", "cms", "-D", "-i", str(path)],
                                    stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
            if result.returncode:
                continue
            profile = plistlib.loads(result.stdout)
            if selector not in (profile["Name"], profile["UUID"]):
                continue
            ent = profile["Entitlements"]
            if (team in profile["TeamIdentifier"]
                    and ent.get("application-identifier") == f"{team}.{bundle}"
                    and group in ent.get("com.apple.security.application-groups", [])
                    and ent.get("beta-reports-active") and not ent.get("get-task-allow")
                    and not profile.get("ProvisionsAllDevices") and "ProvisionedDevices" not in profile
                    and profile["ExpirationDate"] > datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None)):
                matches.append(profile)
    if len({p["UUID"] for p in matches}) != 1:
        sys.exit(f"Error: install one valid App Store profile for {bundle} and its App Group. "
                 "Check team, expiry and name, or specify its UUID.")
    profile = matches[0]
    return profile["UUID"], {hashlib.sha1(c).hexdigest().upper() for c in profile["DeveloperCertificates"]}


def main(team, bundle, group, app_selector, share_selector):
    share = bundle + ".ShareExtension"
    app_id, app_certs = resolve_profile(app_selector, bundle, team, group)
    share_id, share_certs = resolve_profile(share_selector, share, team, group)
    identities = subprocess.check_output(["security", "find-identity", "-v", "-p", "codesigning"], text=True)
    valid = set(re.findall(r'([A-F0-9]{40}) "Apple Distribution: [^"]+ \(' + re.escape(team) + r'\)"', identities))
    common = valid & app_certs & share_certs
    if len(common) != 1:
        sys.exit("Error: install one valid Apple Distribution certificate and private key shared by both profiles.")
    print(common.pop())
    print(app_id)
    print(share_id)


if __name__ == "__main__":
    main(*sys.argv[1:])
