#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Print the AltStore source for an IPA: altstore-source.py IPA URL_OF_THE_IPA > altstore.json"""
import datetime
import hashlib
import json
import plistlib
import re
import sys
import zipfile

path, url = sys.argv[1:]
with open(path, "rb") as file:
    digest = hashlib.file_digest(file, "sha256").hexdigest()
    size = file.tell()
with zipfile.ZipFile(path) as archive:
    info = plistlib.loads(archive.read("Payload/Andarium.app/Info.plist"))
with open("Andarium/Config/Andarium.entitlements", "rb") as file:
    entitlements = sorted(plistlib.load(file))
site = "https://github.com/vytska69/androidas"
icon = "https://raw.githubusercontent.com/vytska69/androidas/main/sideload/andarium.png"
privacy = {k: v for k, v in info.items() if re.fullmatch("NS.*UsageDescription", k)}
version = {
    "version": info["CFBundleShortVersionString"],
    "buildVersion": info["CFBundleVersion"],
    "date": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "downloadURL": url,
    "size": size,
    "sha256": digest,
    "minOSVersion": info["MinimumOSVersion"],
}
app = {
    "name": info["CFBundleDisplayName"],
    "bundleIdentifier": info["CFBundleIdentifier"],
    "developerName": "vytska69",
    "subtitle": "Android iPhone telefone (sistema nepridėta)",
    "localizedDescription": "Pakeista „Andarium“ versija; jos autorius imxieyi šios versijos nekūrė ir neprižiūri. "
    "Operacinės sistemos programėlėje nėra: Android 17 programinės įrangos failą pasirenkate patys. "
    f"Reikia iOS 26 arba naujesnės.\n\nPirminis kodas (GPL-2.0-or-later): {site}",
    "iconURL": icon,
    "category": "utilities",
    "versions": [version],
    "appPermissions": {"entitlements": entitlements, "privacy": privacy},
}
source = {"name": app["name"], "iconURL": icon, "website": site, "apps": [app], "news": []}
print(json.dumps(source, ensure_ascii=False, indent=2))
