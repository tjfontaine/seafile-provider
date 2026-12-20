#!/usr/bin/env python3
"""Check a release before it is published to an update feed (ARCHITECTURE.md, "Updates").

Given the zip and the appcast <item> fragment that scripts/release.sh wrote, checks:
  - the item is well-formed XML (no DOCTYPE), with sparkle:version, sparkle:shortVersionString,
    sparkle:minimumSystemVersion and an enclosure with url, length and sparkle:edSignature;
  - the enclosure's file name is the zip's, and its length is the zip's size;
  - the zip's sha256 matches the item's seafile:sha256;
  - the EdDSA (ed25519) signature verifies with the public key (Sparkle signs the archive's bytes);
  - the version is greater than every version in the current feed (Sparkle never downgrades; a rollback
    is old code under a new build number), and the current feed is well-formed.

The public key and the feed directory come from arguments, or from a JSON config (--config, or the
SEAFILE_APP_UPDATES_CONFIG environment variable) with "ed_public_key" and "nas_dir"; the current feed is
then <nas_dir>/<channel>/appcast.xml. A missing current feed is a first release.

Needs Python 3.9+ and the `cryptography` package. Exit status: 0 ok, 1 a check failed, 2 usage, 3 no
`cryptography`.
"""
import argparse
import base64
import hashlib
import json
import os
import sys
import xml.etree.ElementTree as ET

SPARKLE = "http://www.andymatuschak.org/xml-namespaces/sparkle"
SEAFILE = "https://github.com/tjfontaine/seafile-provider/appcast"
CONFIG_ENV = "SEAFILE_APP_UPDATES_CONFIG"


class Failed(Exception):
    pass


def parse_xml(data: bytes, what: str) -> ET.Element:
    # a release item or a feed never needs a DTD; refusing one rules out entity expansion
    if b"<!DOCTYPE" in data.upper() or b"<!ENTITY" in data.upper():
        raise Failed(f"{what}: has a DOCTYPE or ENTITY")
    try:
        return ET.fromstring(data)
    except ET.ParseError as e:
        raise Failed(f"{what}: not well-formed XML ({e})")


def text(item: ET.Element, ns: str, name: str) -> str:
    el = item.find(f"{{{ns}}}{name}")
    if el is None or not (el.text or "").strip():
        raise Failed(f"item: no {name}")
    return el.text.strip()


def item_version(item: ET.Element) -> int:
    """sparkle:version as an element (what release.sh writes) or, in older feeds, an enclosure attribute."""
    el = item.find(f"{{{SPARKLE}}}version")
    v = el.text.strip() if el is not None and el.text else None
    if v is None:
        enc = item.find("enclosure")
        v = enc.get(f"{{{SPARKLE}}}version") if enc is not None else None
    if v is None or not v.isdigit():
        raise Failed(f"version {v!r} is not a build number")
    return int(v)


def feed_versions(data: bytes) -> list:
    root = parse_xml(data, "current feed")
    if root.tag != "rss" or root.find("channel") is None:
        raise Failed("current feed: not an rss feed with a channel")
    return [item_version(i) for i in root.iter("item")]


def load_ed25519():
    try:
        from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey
        from cryptography.exceptions import InvalidSignature
    except ImportError:
        return None
    return Ed25519PublicKey, InvalidSignature


def verify(zip_path: str, item_data: bytes, public_key_b64: str, current_feed: bytes = None,
           min_system: str = "26.0") -> dict:
    """Returns a summary; raises Failed on the first check that fails."""
    crypto = load_ed25519()
    if crypto is None:
        raise RuntimeError("the Python package 'cryptography' is not installed")
    Ed25519PublicKey, InvalidSignature = crypto

    item = parse_xml(item_data, "item")
    if item.tag != "item":
        raise Failed(f"item: root element is {item.tag!r}, not item")
    version = item_version(item)
    short = text(item, SPARKLE, "shortVersionString")
    minimum = text(item, SPARKLE, "minimumSystemVersion")
    if minimum != min_system:
        raise Failed(f"item: minimumSystemVersion {minimum}, expected {min_system}")
    enc = item.find("enclosure")
    if enc is None:
        raise Failed("item: no enclosure")
    url, length, sig = enc.get("url"), enc.get("length"), enc.get(f"{{{SPARKLE}}}edSignature")
    if not url or not length or not sig:
        raise Failed("item: enclosure needs url, length and sparkle:edSignature")
    if not url.startswith("https://"):
        raise Failed("item: enclosure url is not https")
    if url.rsplit("/", 1)[-1] != os.path.basename(zip_path):
        raise Failed(f"item: enclosure names {url.rsplit('/', 1)[-1]!r}, the zip is {os.path.basename(zip_path)!r}")

    with open(zip_path, "rb") as f:
        data = f.read()
    if not length.isdigit() or int(length) != len(data):
        raise Failed(f"length: item says {length}, zip is {len(data)} bytes")
    digest = hashlib.sha256(data).hexdigest()
    want = text(item, SEAFILE, "sha256").lower()
    if want != digest:
        raise Failed(f"sha256: item says {want}, zip is {digest}")

    try:
        key = base64.b64decode(public_key_b64, validate=True)
        signature = base64.b64decode(sig, validate=True)
    except (ValueError, TypeError):
        raise Failed("public key or signature is not base64")
    if len(key) != 32:
        raise Failed("public key is not 32 bytes")
    try:
        Ed25519PublicKey.from_public_bytes(key).verify(signature, data)
    except InvalidSignature:
        raise Failed("edSignature does not verify with the public key")

    current = 0
    if current_feed is not None:
        versions = feed_versions(current_feed)
        current = max(versions, default=0)
        if version <= current:
            raise Failed(f"version {version} is not greater than the feed's {current}")
    return {"version": version, "shortVersion": short, "sha256": digest, "length": len(data),
            "feed_version": current, "commit": (item.findtext(f"{{{SEAFILE}}}commit") or "").strip()}


def main(argv=None) -> int:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    p.add_argument("zip")
    p.add_argument("item", help="the appcast <item> fragment release.sh wrote")
    p.add_argument("--config", help=f"JSON with ed_public_key and nas_dir (default: ${CONFIG_ENV})")
    p.add_argument("--public-key", help="base64 EdDSA public key (default: the config's ed_public_key)")
    p.add_argument("--channel", default="beta", help="feed the release goes to (default beta)")
    p.add_argument("--current-feed", help="the feed's appcast.xml now (default: <nas_dir>/<channel>/appcast.xml)")
    p.add_argument("--min-system", default="26.0")
    a = p.parse_args(argv)

    config = {}
    cpath = a.config or os.environ.get(CONFIG_ENV)
    if cpath:
        with open(cpath) as f:
            config = json.load(f)
    key = a.public_key or config.get("ed_public_key")
    if not key:
        print("verify-release: no public key (--public-key, or ed_public_key in --config)", file=sys.stderr)
        return 2
    feed_path = a.current_feed
    if not feed_path and config.get("nas_dir"):
        feed_path = os.path.join(config["nas_dir"], a.channel, "appcast.xml")
    feed = None
    if feed_path and os.path.exists(feed_path):
        with open(feed_path, "rb") as f:
            feed = f.read()
    elif feed_path:
        print(f"verify-release: no current feed at {feed_path}: first release on {a.channel}")
    else:
        print("verify-release: no current feed given: version not compared", file=sys.stderr)

    with open(a.item, "rb") as f:
        item = f.read()
    try:
        s = verify(a.zip, item, key, feed, a.min_system)
    except RuntimeError as e:
        print(f"verify-release: {e}", file=sys.stderr)
        return 3
    except Failed as e:
        print(f"verify-release: FAIL: {e}", file=sys.stderr)
        return 1
    print(f"verify-release: ok: build {s['version']} ({s['shortVersion']}, {s['commit'] or 'no commit'}), "
          f"{s['length']} bytes, sha256 {s['sha256']}, feed was at {s['feed_version']}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
