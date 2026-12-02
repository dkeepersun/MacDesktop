"""Check an appcast that Sparkle's generate_appcast wrote for one app, before scripts/release.sh ships it (DKS-502).

generate_appcast reads the versions from the app inside the update archive and does not fail when it cannot
sign: if the app's SUPublicEDKey does not belong to the private key, it leaves out the archive's signature and
still exits 0. The apps require a signed feed (SURequireSignedFeed), so an appcast that misses either signature,
names the wrong versions or points somewhere else would only fail later, on every installed app. This check
stops the release instead.

Usage: check_appcast.py APPCAST ARCHIVE VERSION BUILD DOWNLOAD_URL_PREFIX
Prints the archive's EdDSA signature, for `sign_update --verify ARCHIVE SIGNATURE`. Errors go to stderr with
exit status 1.
"""

from pathlib import Path
import re
import sys
import xml.etree.ElementTree as ElementTree

SPARKLE = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"


class AppcastError(Exception):
    pass


def check(appcast: Path, archive: Path, version: str, build: str, prefix: str) -> str:
    """Return the archive's signature if `appcast` offers exactly this archive as `version` (`build`), signed."""
    text = appcast.read_text()
    feed_signature = re.search(r"<!-- sparkle-signatures:\s*edSignature: (\S+)\s+length: (\d+)\s*-->\s*$", text)
    if not feed_signature:
        raise AppcastError(f"{appcast.name}: appcast 本身没有签名（缺 sparkle-signatures）")
    try:
        root = ElementTree.fromstring(text)
    except ElementTree.ParseError as error:
        raise AppcastError(f"{appcast.name}: 不是合法的 XML：{error}") from error
    items = root.findall("./channel/item")
    if len(items) != 1:
        raise AppcastError(f"{appcast.name}: 应该只有本次发布这一项，实际有 {len(items)} 项")
    [item] = items
    found = {
        "sparkle:version": item.findtext(f"{SPARKLE}version"),
        "sparkle:shortVersionString": item.findtext(f"{SPARKLE}shortVersionString"),
    }
    expected = {"sparkle:version": build, "sparkle:shortVersionString": version}
    if found != expected:
        raise AppcastError(f"{appcast.name}: 版本应为 {expected}（构建号、版本），实际是 {found}")
    if not (item.findtext("description") or "").strip():
        raise AppcastError(f"{appcast.name}: 没有发行说明")
    enclosure = item.find("enclosure")
    if enclosure is None:
        raise AppcastError(f"{appcast.name}: 没有 enclosure")
    url = prefix + archive.name
    if enclosure.get("url") != url:
        raise AppcastError(f"{appcast.name}: 下载地址应为 {url}，实际是 {enclosure.get('url')}")
    if enclosure.get("length") != str(archive.stat().st_size):
        raise AppcastError(f"{appcast.name}: 更新包长度 {enclosure.get('length')} 和 {archive.name} 不符")
    signature = enclosure.get(f"{SPARKLE}edSignature")
    if not signature:
        raise AppcastError(
            f"{appcast.name}: 更新包没有 EdDSA 签名。App 里的 SUPublicEDKey 和钥匙串里的私钥不配对时，"
            "generate_appcast 会悄悄不签。运行 scripts/setup-update-signing.sh 检查"
        )
    return signature


def main(arguments: list[str]) -> int:
    if len(arguments) != 5:
        print(f"usage: {Path(sys.argv[0]).name} APPCAST ARCHIVE VERSION BUILD DOWNLOAD_URL_PREFIX", file=sys.stderr)
        return 2
    appcast, archive, version, build, prefix = arguments
    try:
        print(check(Path(appcast), Path(archive), version, build, prefix))
    except (OSError, AppcastError) as error:
        print(error, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
