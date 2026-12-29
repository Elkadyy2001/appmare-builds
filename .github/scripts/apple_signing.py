"""Certificates and provisioning profile for one iPhone or Mac build, from the customer's App Store Connect key.

fastlane made a NEW distribution certificate in every build (the machine starts empty), also in builds that failed, and
Apple allows only a few per account: after some publishes every build was refused. Here the certificate's private key is
computed from the customer's own App Store Connect key, so each build finds the certificate the first one made. Nothing is
stored anywhere, and whoever has that key could make certificates anyway.

  apple_signing.py <bundle id> <ios|mac> <output folder>
Environment: APIKEY (.p8 text), KEYID, ISSUERID. ASC_URL replaces Apple's address in the tests.
Writes key.pem, *.cer, the profile and profile-name.txt. Problems end the build with one plain sentence.
"""
import base64, hashlib, hmac, json, os, subprocess, sys, time, urllib.error, urllib.request
from Crypto.Hash import SHA256
from Crypto.PublicKey import ECC, RSA
from Crypto.Signature import DSS

BASE = os.environ.get("ASC_URL", "https://api.appstoreconnect.apple.com") + "/v1/"


def fail(text):
    print("error: " + text)
    sys.exit(1)


def private_key(p8):
    """The same 2048-bit key for the same App Store Connect key (pycryptodome's version is pinned in build.sh)."""
    seed = hashlib.sha256(b"appmare apple signing v1" + "".join(p8.split()).encode()).digest()
    state = {"n": 0, "left": b""}

    def random(size):
        while len(state["left"]) < size:
            state["left"] += hmac.new(seed, state["n"].to_bytes(8, "big"), hashlib.sha256).digest()
            state["n"] += 1
        out, state["left"] = state["left"][:size], state["left"][size:]
        return out

    return RSA.generate(2048, randfunc=random)


def token(p8, key_id, issuer):
    def part(value):
        return base64.urlsafe_b64encode(value).rstrip(b"=")
    now = int(time.time())
    text = part(json.dumps({"alg": "ES256", "kid": key_id, "typ": "JWT"}).encode()) + b"." + part(json.dumps(
        {"iss": issuer, "iat": now - 30, "exp": now + 900, "aud": "appstoreconnect-v1"}).encode())
    return (text + b"." + part(DSS.new(ECC.import_key(p8), "fips-186-3").sign(SHA256.new(text)))).decode()


def call(auth, method, path, body=None):
    url = path if path.startswith("http") else BASE + path
    request = urllib.request.Request(url, method=method, data=json.dumps(body).encode() if body else None,
                                     headers={"Authorization": "Bearer " + auth, "Content-Type": "application/json"})
    for attempt in range(4):
        try:
            with urllib.request.urlopen(request, timeout=60) as answer:
                text = answer.read()
                return json.loads(text) if text else {}
        except urllib.error.HTTPError as error:
            if error.code in (429, 500, 502, 503, 504) and attempt < 3:
                time.sleep(5 * (attempt + 1))
                continue
            try:
                errors = json.loads(error.read()).get("errors", [])
            except ValueError:
                errors = []
            detail = "; ".join(e.get("detail") or e.get("title") or "" for e in errors)
            if error.code == 401:
                fail("Apple did not accept the App Store Connect key. Check the key file, Key ID and Issuer ID.")
            if error.code == 403:
                fail("Apple refused: " + (detail or "no permission") + " The key needs the App Manager or Admin role, and any new Apple agreement must be accepted at developer.apple.com.")
            raise RuntimeError(f"{error.code} {detail}")


def every(auth, path):
    page = call(auth, "GET", path)
    while True:
        yield from page.get("data", [])
        following = (page.get("links") or {}).get("next")
        if not following:
            return
        page = call(auth, "GET", following)


def public_key(certificate):
    """The certificate's public key as DER, to see which certificate belongs to our key."""
    made = subprocess.run(["openssl", "x509", "-inform", "DER", "-noout", "-pubkey"], input=certificate, capture_output=True)
    return RSA.import_key(made.stdout).export_key("DER") if made.returncode == 0 and made.stdout else b""


def certificate(auth, key, kind, folder):
    for item in every(auth, f"certificates?filter[certificateType]={kind}&limit=200"):
        content = base64.b64decode(item["attributes"].get("certificateContent") or "")
        if content and public_key(content) == key.publickey().export_key("DER"):
            print(f">>> {kind}: the certificate of the last publish is used again")
            break
    else:
        csr = subprocess.run(["openssl", "req", "-new", "-key", os.path.join(folder, "key.pem"), "-subj", "/CN=AppMare publishing", "-outform", "PEM"],
                             capture_output=True, check=True).stdout.decode()
        try:
            item = call(auth, "POST", "certificates", {"data": {"type": "certificates", "attributes": {"certificateType": kind, "csrContent": csr}}})["data"]
        except RuntimeError as problem:
            fail(f"Apple did not make a certificate ({problem}). An account can have only a few: remove one you no longer use at developer.apple.com > Certificates, then publish again.")
        content = base64.b64decode(item["attributes"]["certificateContent"])
        print(f">>> {kind}: new certificate; the next publishes use it too")
    with open(os.path.join(folder, kind + ".cer"), "wb") as file:
        file.write(content)
    return item["id"]


def main():
    bundle, system, folder = sys.argv[1:4]
    p8 = os.environ["APIKEY"].strip()
    os.makedirs(folder, exist_ok=True)
    try:
        auth = token(p8, os.environ["KEYID"].strip(), os.environ["ISSUERID"].strip())
    except (ValueError, IndexError):
        fail("The App Store Connect key file is not a valid .p8 key. Upload the file Apple gave you, unchanged.")
    key = private_key(p8)
    path = os.path.join(folder, "key.pem")
    with open(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "wb") as file:
        file.write(key.export_key("PEM"))

    app = next((b for b in every(auth, f"bundleIds?filter[identifier]={bundle}&limit=200") if b["attributes"]["identifier"] == bundle), None)
    if not app:
        fail(f"The app id {bundle} is not in this Apple account. Add it at developer.apple.com > Identifiers and make the app in App Store Connect, then publish again.")
    if os.environ.get("NEEDS_PUSH") == "1":
        have = {c["attributes"]["capabilityType"] for c in every(auth, f"bundleIds/{app['id']}/bundleIdCapabilities")}
        if "PUSH_NOTIFICATIONS" not in have:
            call(auth, "POST", "bundleIdCapabilities", {"data": {"type": "bundleIdCapabilities", "attributes": {"capabilityType": "PUSH_NOTIFICATIONS", "settings": []},
                 "relationships": {"bundleId": {"data": {"type": "bundleIds", "id": app["id"]}}}}})
            print(">>> Push notifications turned on for this app id")

    signing = certificate(auth, key, "DISTRIBUTION", folder)
    if system == "mac":
        certificate(auth, key, "MAC_INSTALLER_DISTRIBUTION", folder)

    # A profile lists the certificate and the app's abilities of the moment it was made: a fresh one each time, under one name.
    kind = "MAC_CATALYST_APP_STORE" if system == "mac" else "IOS_APP_STORE"
    name = f"AppMare {bundle} {system}"
    for old in list(every(auth, f"profiles?filter[profileType]={kind}&limit=200")):
        if old["attributes"]["name"] == name:
            call(auth, "DELETE", "profiles/" + old["id"])
    made = call(auth, "POST", "profiles", {"data": {"type": "profiles", "attributes": {"name": name, "profileType": kind}, "relationships": {
        "bundleId": {"data": {"type": "bundleIds", "id": app["id"]}}, "certificates": {"data": [{"type": "certificates", "id": signing}]}}}})["data"]
    with open(os.path.join(folder, made["attributes"]["uuid"] + (".provisionprofile" if system == "mac" else ".mobileprovision")), "wb") as file:
        file.write(base64.b64decode(made["attributes"]["profileContent"]))
    with open(os.path.join(folder, "profile-name.txt"), "w") as file:
        file.write(name)


if __name__ == "__main__":
    try:
        main()
    except RuntimeError as problem:
        fail(f"Apple answered: {problem}")
