"""Tests for scripts/verify-release.py, with a throwaway ed25519 key made in the test (never a real one).

    python3 -m unittest discover -s scripts/tests
"""
import base64
import hashlib
import importlib.util
import io
import json
import os
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from cryptography.hazmat.primitives.serialization import Encoding, PublicFormat

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("verify_release", os.path.join(HERE, "..", "verify-release.py"))
vr = importlib.util.module_from_spec(spec)
spec.loader.exec_module(vr)


def item_xml(name, data, sig, version=413, short="0.2.0", minimum="26.0", length=None, sha=None,
             url_base="https://updates.example.org/app/beta"):
    return f"""<item xmlns:sparkle="{vr.SPARKLE}" xmlns:seafile="{vr.SEAFILE}">
  <title>Version {short} ({version})</title>
  <sparkle:version>{version}</sparkle:version>
  <sparkle:shortVersionString>{short}</sparkle:shortVersionString>
  <sparkle:minimumSystemVersion>{minimum}</sparkle:minimumSystemVersion>
  <seafile:commit>abcdef0</seafile:commit>
  <seafile:sha256>{sha or hashlib.sha256(data).hexdigest()}</seafile:sha256>
  <enclosure url="{url_base}/{name}" length="{len(data) if length is None else length}" type="application/octet-stream" sparkle:edSignature="{sig}"/>
</item>
""".encode()


def feed_xml(*versions, attribute=False):
    items = "".join(
        f'<item><enclosure url="https://x.example/a.zip" length="1" sparkle:version="{v}"/></item>' if attribute
        else f"<item><sparkle:version>{v}</sparkle:version></item>" for v in versions)
    return f'<?xml version="1.0"?><rss version="2.0" xmlns:sparkle="{vr.SPARKLE}"><channel><title>t</title>{items}</channel></rss>'.encode()


class VerifyReleaseTests(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.key = Ed25519PrivateKey.generate()
        self.pub = base64.b64encode(self.key.public_key().public_bytes(Encoding.Raw, PublicFormat.Raw)).decode()
        self.data = os.urandom(4096)
        self.name = "Seafile-0.2.0-413.zip"
        self.zip = os.path.join(self.dir, self.name)
        with open(self.zip, "wb") as f:
            f.write(self.data)
        self.sig = base64.b64encode(self.key.sign(self.data)).decode()

    def item(self, **kw):
        return item_xml(self.name, self.data, kw.pop("sig", self.sig), **kw)

    def fails(self, msg, item=None, key=None, feed=None):
        with self.assertRaises(vr.Failed) as c:
            vr.verify(self.zip, item or self.item(), key or self.pub, feed)
        self.assertIn(msg, str(c.exception))

    def test_good_release(self):
        s = vr.verify(self.zip, self.item(), self.pub, feed_xml(400, 412))
        self.assertEqual((s["version"], s["shortVersion"], s["feed_version"], s["commit"]), (413, "0.2.0", 412, "abcdef0"))
        self.assertEqual(s["sha256"], hashlib.sha256(self.data).hexdigest())
        # first release on a channel: no feed
        self.assertEqual(vr.verify(self.zip, self.item(), self.pub, None)["feed_version"], 0)
        # an empty feed, and an older feed that put the version on the enclosure
        self.assertEqual(vr.verify(self.zip, self.item(), self.pub, feed_xml())["feed_version"], 0)
        self.assertEqual(vr.verify(self.zip, self.item(), self.pub, feed_xml(410, attribute=True))["feed_version"], 410)

    def test_signature(self):
        with open(self.zip, "wb") as f:
            f.write(self.data[:-1] + bytes([self.data[-1] ^ 1]))  # same size, one bit changed
        self.fails("sha256")  # the sha256 catches it first
        h = hashlib.sha256(open(self.zip, "rb").read()).hexdigest()
        self.fails("edSignature does not verify", item=self.item(sha=h))
        with open(self.zip, "wb") as f:
            f.write(self.data)
        other = base64.b64encode(Ed25519PrivateKey.generate().public_key().public_bytes(Encoding.Raw, PublicFormat.Raw)).decode()
        self.fails("edSignature does not verify", key=other)
        self.fails("not 32 bytes", key=base64.b64encode(b"short").decode())
        self.fails("not base64", key="not base64!!")
        self.fails("edSignature does not verify", item=self.item(sig=base64.b64encode(bytes(64)).decode()))

    def test_length_sha_and_name(self):
        self.fails("length", item=self.item(length=len(self.data) + 1))
        self.fails("sha256", item=self.item(sha="0" * 64))
        self.fails("enclosure names", item=item_xml("Other.zip", self.data, self.sig))
        self.fails("not https", item=self.item(url_base="http://updates.example.org/app"))
        self.fails("minimumSystemVersion", item=self.item(minimum="15.0"))

    def test_version_must_rise(self):
        self.fails("not greater than the feed's 413", feed=feed_xml(413))
        self.fails("not greater than the feed's 500", feed=feed_xml(500, 12))
        self.fails("not a build number", item=self.item(version="0.2"))

    def test_xml(self):
        self.fails("not well-formed", item=self.item()[:-12])
        self.fails("DOCTYPE", item=b'<!DOCTYPE item [<!ENTITY a "x">]>' + self.item())
        self.fails("root element", item=b"<rss/>")
        self.fails("current feed: not well-formed", feed=b"<rss><channel>")
        self.fails("not an rss feed", feed=b"<feed/>")
        broken = self.item().replace(b"<sparkle:shortVersionString>0.2.0</sparkle:shortVersionString>", b"")
        self.fails("no shortVersionString", item=broken)

    def run_main(self, *argv, env=None):
        out, err = io.StringIO(), io.StringIO()
        old = os.environ.get(vr.CONFIG_ENV)
        if env:
            os.environ[vr.CONFIG_ENV] = env
        try:
            with redirect_stdout(out), redirect_stderr(err):
                rc = vr.main(list(argv))
        finally:
            if old is None:
                os.environ.pop(vr.CONFIG_ENV, None)
            else:
                os.environ[vr.CONFIG_ENV] = old
        return rc, out.getvalue() + err.getvalue()

    def test_cli_reads_key_and_feed_from_config(self):
        item = os.path.join(self.dir, "item.xml")
        with open(item, "wb") as f:
            f.write(self.item())
        nas = os.path.join(self.dir, "nas")
        os.makedirs(os.path.join(nas, "beta"))
        config = os.path.join(self.dir, "updates.json")
        with open(config, "w") as f:
            json.dump({"ed_public_key": self.pub, "nas_dir": nas}, f)
        rc, out = self.run_main(self.zip, item, "--config", config)
        self.assertEqual(rc, 0, out)
        self.assertIn("first release on beta", out)
        with open(os.path.join(nas, "beta", "appcast.xml"), "wb") as f:
            f.write(feed_xml(413))
        rc, out = self.run_main(self.zip, item, env=config)  # from the environment
        self.assertEqual(rc, 1, out)
        self.assertIn("not greater", out)
        rc, out = self.run_main(self.zip, item, "--config", config, "--channel", "stable")
        self.assertEqual(rc, 0, out)
        rc, out = self.run_main(self.zip, item)
        self.assertEqual(rc, 2, out)


if __name__ == "__main__":
    unittest.main()
