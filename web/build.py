#!/usr/bin/env python3
"""Builds pulsar-demo.html: one self-contained file (QR libraries inlined, trusted phone keys baked in)."""
import json, pathlib
here = pathlib.Path(__file__).resolve().parent
page = (here / "src/page.html").read_text()
trusted = json.loads((here / "trusted.json").read_text()) if (here / "trusted.json").exists() else []
page = page.replace("/*__QRGEN__*/", (here / "vendor/qrcode.js").read_text().replace("</script", "<\\/script"))
page = page.replace("/*__JSQR__*/", (here / "vendor/jsQR.js").read_text().replace("</script", "<\\/script"))
page = page.replace("/*__TRUSTED__*/[]", json.dumps([k["key"] for k in trusted]))
out = here / "pulsar-demo.html"
out.write_text(page)
print(f"wrote {out} ({out.stat().st_size // 1024} KB, {len(trusted)} trusted phone key(s))")
