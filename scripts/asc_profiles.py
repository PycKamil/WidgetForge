#!/usr/bin/env python3
"""Fetches (or creates) Developer ID provisioning profiles through the App Store Connect API
and installs them, for scripts/release.sh.

    asc_profiles.py <key.p8> <key id> <issuer id> <certificate serial> <bundle id>...

Prints "<bundle id>\t<profile name>" per bundle ID. Uses only the standard library and the
openssl CLI (to sign the API token), so it runs on a stock macOS runner.
"""
import base64
import json
import os
import plistlib
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

API = "https://api.appstoreconnect.apple.com/v1"


def b64url(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def der_to_raw(der: bytes) -> bytes:
    """An ECDSA signature from openssl (DER) as JWT's ES256 wants it: r || s, 32 bytes each."""
    def read_int(buf, i):
        assert buf[i] == 0x02
        length = buf[i + 1]
        value = buf[i + 2:i + 2 + length]
        return value.lstrip(b"\0").rjust(32, b"\0"), i + 2 + length
    assert der[0] == 0x30
    i = 3 if der[1] & 0x80 else 2
    r, i = read_int(der, i)
    s, _ = read_int(der, i)
    return r + s


def token(key_path, key_id, issuer):
    header = b64url(json.dumps({"alg": "ES256", "kid": key_id, "typ": "JWT"}).encode())
    now = int(time.time())
    claims = b64url(json.dumps({"iss": issuer, "iat": now, "exp": now + 900, "aud": "appstoreconnect-v1"}).encode())
    signing_input = f"{header}.{claims}".encode()
    der = subprocess.run(["openssl", "dgst", "-sha256", "-sign", key_path], input=signing_input,
                         capture_output=True, check=True).stdout
    return f"{header}.{claims}.{b64url(der_to_raw(der))}"


class Client:
    def __init__(self, jwt):
        self.jwt = jwt

    def call(self, method, path, body=None, query=None):
        url = API + path + ("?" + urllib.parse.urlencode(query) if query else "")
        req = urllib.request.Request(url, method=method, data=json.dumps(body).encode() if body else None)
        req.add_header("Authorization", f"Bearer {self.jwt}")
        req.add_header("Content-Type", "application/json")
        try:
            with urllib.request.urlopen(req, timeout=60) as resp:
                return json.load(resp)
        except urllib.error.HTTPError as e:
            sys.exit(f"App Store Connect API {method} {path}: {e.code} {e.read().decode()[:500]}")


def find_certificate(api, serial):
    for kind in ("DEVELOPER_ID_APPLICATION_G2", "DEVELOPER_ID_APPLICATION"):
        certs = api.call("GET", "/certificates", query={"filter[certificateType]": kind, "limit": 200})["data"]
        for cert in certs:
            if cert["attributes"]["serialNumber"].lstrip("0").upper() == serial.lstrip("0").upper():
                return cert["id"]
    sys.exit(f"No Developer ID Application certificate with serial {serial} on this team")


def find_bundle_id(api, identifier):
    for bundle in api.call("GET", "/bundleIds", query={"filter[identifier]": identifier, "limit": 200})["data"]:
        if bundle["attributes"]["identifier"] == identifier:
            return bundle["id"]
    sys.exit(f"Bundle ID {identifier} isn't registered (build once in Xcode, or add it in the developer portal)")


def profile_for(api, bundle_identifier, cert_id):
    """An active Developer ID profile for this bundle ID and certificate, created if needed."""
    name = f"WidgetForge CI {bundle_identifier}"
    bundle_id = find_bundle_id(api, bundle_identifier)
    existing = api.call("GET", "/profiles", query={
        "filter[name]": name, "filter[profileType]": "MAC_APP_DIRECT", "include": "certificates,bundleId", "limit": 50})
    for profile in existing["data"]:
        # filter[name] matches prefixes too: "...widgetforge.app" also finds "...widgetforge.app.widget".
        bundle = profile["relationships"]["bundleId"].get("data") or {}
        if profile["attributes"]["name"] != name or bundle.get("id") != bundle_id:
            continue
        certs = [c["id"] for c in profile["relationships"]["certificates"].get("data", [])]
        if profile["attributes"]["profileState"] == "ACTIVE" and cert_id in certs:
            return profile
        # Stale (expired, or for a revoked certificate): replace it under the same name.
        api.call("DELETE", f"/profiles/{profile['id']}")
    created = api.call("POST", "/profiles", body={"data": {
        "type": "profiles",
        "attributes": {"name": name, "profileType": "MAC_APP_DIRECT"},
        "relationships": {
            "bundleId": {"data": {"type": "bundleIds", "id": bundle_id}},
            "certificates": {"data": [{"type": "certificates", "id": cert_id}]},
        },
    }})
    return created["data"]


def install(profile):
    content = base64.b64decode(profile["attributes"]["profileContent"])
    # The profile is CMS-signed XML; its UUID names the installed file.
    start, end = content.index(b"<?xml"), content.index(b"</plist>") + len(b"</plist>")
    uuid = plistlib.loads(content[start:end])["UUID"]
    home = os.path.expanduser("~")
    for folder in ("Library/Developer/Xcode/UserData/Provisioning Profiles", "Library/MobileDevice/Provisioning Profiles"):
        path = os.path.join(home, folder)
        os.makedirs(path, exist_ok=True)
        with open(os.path.join(path, f"{uuid}.provisionprofile"), "wb") as f:
            f.write(content)


def main():
    if len(sys.argv) < 6:
        sys.exit(__doc__)
    key_path, key_id, issuer, serial, *bundle_ids = sys.argv[1:]
    api = Client(token(key_path, key_id, issuer))
    cert_id = find_certificate(api, serial)
    for identifier in bundle_ids:
        profile = profile_for(api, identifier, cert_id)
        install(profile)
        print(f"{identifier}\t{profile['attributes']['name']}")


if __name__ == "__main__":
    main()
