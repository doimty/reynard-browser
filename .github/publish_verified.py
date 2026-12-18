"""Publish the exact packages from a successful full branch build."""
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import urllib.parse
import urllib.request
import zipfile


REPO = os.environ["GITHUB_REPOSITORY"]
COMMIT = os.environ["EXPECTED_COMMIT"]
TAG = os.environ["RELEASE_TAG"]
RUN = os.environ["VERIFIED_RUN_ID"]
PACKAGES = ("Reynard.ipa", "Reynard-TrollStore.tipa")
DIST = Path("dist")


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def gh(*args):
    return subprocess.check_output(["gh", *args], text=True)


def api(path):
    return json.loads(gh("api", f"repos/{REPO}" + (f"/{path}" if path else "")))


def check_run():
    require(RUN.isdecimal(), "Build run ID must be numeric")
    version = re.search(
        r"^CURRENT_VERSION = (.+)$",
        Path("browser/Configuration/Reynard.xcconfig").read_text(),
        re.MULTILINE,
    ).group(1)
    require(TAG == version and re.fullmatch(r"[0-9]+(?:\.[0-9]+){3}", TAG), "Release version mismatch")
    run = api(f"actions/runs/{RUN}")
    require(run["status"] == "completed" and run["conclusion"] == "success", "Build did not succeed")
    require(run["head_sha"] == COMMIT, "Build commit differs from release workflow commit")
    require(run["head_branch"] == "zh-hans/upstream-main" and run["event"] == "push", "Expected a full branch push build")
    require(run["path"] == ".github/workflows/build.yml", "Expected Build Reynard workflow")
    artifacts = api(f"actions/runs/{RUN}/artifacts?per_page=100")["artifacts"]
    for name in PACKAGES:
        matches = [a for a in artifacts if a["name"] == name and not a["expired"]]
        require(len(matches) == 1, f"Missing or ambiguous artifact: {name}")
    print(f"Verified successful full build {RUN} at {COMMIT}, version {TAG}")


def check_packages():
    check_run()
    source = json.loads(Path("browser/Reynard/Resources/Localizable.xcstrings").read_text())["strings"]
    expected_zh = {key: value["localizations"]["zh-Hans"] for key, value in source.items() if "zh-Hans" in value.get("localizations", {})}
    require(len(expected_zh) == 551, "Expected 551 zh-Hans translations")
    manifest = {}
    for name in PACKAGES:
        package = DIST / name
        with zipfile.ZipFile(package) as archive:
            require(archive.testzip() is None, f"ZIP CRC failure: {name}")
            prefix = "Payload/Reynard.app/"
            info = plistlib.loads(archive.read(prefix + "Info.plist"))
            helper = plistlib.loads(archive.read(prefix + "PlugIns/Reynard Helper.appex/Info.plist"))
            require(info["CFBundleShortVersionString"] == TAG, "Package version mismatch")
            require(info["CFBundleVersion"] == COMMIT[:7], "Package build commit mismatch")
            require(info["CFBundleDisplayName"] == "Reynard", "Unexpected display name")
            require(info["CFBundleIdentifier"] == "com.minh-ton.Reynard", "Unexpected bundle ID")
            require(all("nightly" not in str(info.get(key, "")).lower() for key in ("CFBundleName", "CFBundleDisplayName", "CFBundleShortVersionString")), "Nightly package refused")
            require(info.get("CADisableMinimumFrameDurationOnPhone") is True and helper.get("CADisableMinimumFrameDurationOnPhone") is True, "Missing 120Hz flags")
            xul = archive.read(prefix + "Frameworks/XUL")
            require(b"R120DisableHostPulse" in xul and b"sR120CompositorVsyncActive" in xul, "Missing 120Hz engine markers")
            app_binary = archive.read(prefix + "Reynard")
            require(b"https://github.com/doimty/reynard-browser/releases/download/0.0.1-a1/source.json" in app_binary, "Unexpected application update source")
            require(b"KeyboardDismissalActionBar" not in app_binary, "Keyboard Done bar remains in package")
            module = archive.read(prefix + "Frameworks/GeckoView.framework/Frameworks/modules/addons/AddonSettings.sys.mjs").decode()
            for constant in ("REQUIRE_SIGNING", "LANGPACKS_REQUIRE_SIGNING"):
                require(module.count(f'makeConstant("{constant}", false)') == 1, f"Unsigned extensions disabled: {constant}")
            text = plistlib.loads(archive.read(prefix + "zh-Hans.lproj/Localizable.strings"))
            plurals = plistlib.loads(archive.read(prefix + "zh-Hans.lproj/Localizable.stringsdict"))
            for key, value in expected_zh.items():
                if "stringUnit" in value:
                    require(text.get(key) == value["stringUnit"]["value"], f"Translation mismatch: {key}")
                else:
                    rules = [v for v in plurals[key].values() if isinstance(v, dict) and v.get("NSStringFormatSpecTypeKey") == "NSStringPluralRuleType"]
                    require(any(all(rule.get(form) == unit["stringUnit"]["value"] for form, unit in value["variations"]["plural"].items()) for rule in rules), f"Plural mismatch: {key}")
            if name.endswith(".tipa"):
                require(prefix + "ts_ptrace_jit" in archive.namelist(), "TrollStore JIT helper missing")
        data = package.read_bytes()
        manifest[name] = {"bytes": len(data), "sha256": hashlib.sha256(data).hexdigest()}
    (DIST / "verification.json").write_text(json.dumps({"result": "PASS", "commit": COMMIT, "run_id": RUN, "version": TAG, "zh_Hans": 551, "packages": manifest}, indent=2) + "\n")
    (DIST / "SHA256SUMS").write_text("".join(f"{value['sha256']}  {name}\n" for name, value in manifest.items()))
    notes = f"""新功能与改进
- 合入上游 3010c7e：标签概览出现后，甩动手势可继续自然滑行；概览滚动过程中也可直接点选标签。
- 合入上游 d5aca4e（#611）：TXM 设备按 1 MiB 分块准备 JIT 内存，并行附加多个标签页的 JIT，预热连接以缩短等待。
- 去掉键盘上方「完成」栏，保留文本输入、输入框避让及原有收键盘方式。

本分支特性
- 保留 120Hz 相关配置与内核补丁、551 条简体中文、未签名扩展支持及本分支更新源。
- Firefox 内核为 162.0.1；版本采用上游版本加 fork 后缀：{TAG}。

安装方式
- TrollStore 用户安装 Reynard-TrollStore.tipa。
- AltStore / SideStore 用户使用 Reynard.ipa，并保留应用扩展。

构建与校验
- 构建提交：{COMMIT}
- 全量构建：https://github.com/{REPO}/actions/runs/{RUN}
- 已校验版本、构建提交、非 Nightly、120Hz 标志与内核标记、551 条中文和未签名扩展配置。
- 动画观感及设备实际帧率仍需真机使用验证。
"""
    (DIST / "release-notes.zh-CN.md").write_text(notes)
    print(json.dumps(manifest, indent=2))


def publish():
    check_packages()
    tags = api("git/matching-refs/tags/" + TAG)
    existing_tags = [ref for ref in tags if ref["ref"] == "refs/tags/" + TAG]
    require(all(ref["object"]["type"] == "commit" and ref["object"]["sha"] == COMMIT for ref in existing_tags),
            "Existing tag targets a different commit")
    matches = [r for r in api("releases?per_page=100") if r["tag_name"] == TAG]
    require(len(matches) <= 1, "Ambiguous release tag")
    if not matches:
        release = json.loads(gh(
            "api", "--method", "POST", f"repos/{REPO}/releases",
            "-f", "tag_name=" + TAG, "-f", "target_commitish=" + COMMIT,
            "-f", "name=Reynard " + TAG,
            "-f", "body=" + (DIST / "release-notes.zh-CN.md").read_text(),
            "-F", "draft=true", "-F", "prerelease=false",
        ))
        matches = [release]
    published = [r for r in matches if not r["draft"]]
    require(len(published) <= 1, "Ambiguous published release")
    release = published[0] if published else min(matches, key=lambda r: r["id"])
    require(release["target_commitish"] == COMMIT, "Release targets a different commit")
    release_path = f"releases/{release['id']}"
    if release["draft"]:
        for name in (*PACKAGES, "SHA256SUMS", "verification.json"):
            data = (DIST / name).read_bytes()
            digest = "sha256:" + hashlib.sha256(data).hexdigest()
            assets = [a for a in release["assets"] if a["name"] == name]
            require(len(assets) <= 1, f"Ambiguous release asset: {name}")
            if assets and assets[0].get("digest") == digest and assets[0]["size"] == len(data):
                continue
            if assets:
                gh("api", "--method", "DELETE", f"repos/{REPO}/releases/assets/{assets[0]['id']}")
            upload_url = release["upload_url"].split("{")[0]
            require(urllib.parse.urlsplit(upload_url).hostname == "uploads.github.com", "Unexpected upload host")
            request = urllib.request.Request(
                upload_url + "?" + urllib.parse.urlencode({"name": name}), data=data, method="POST",
                headers={"Authorization": "Bearer " + os.environ["GH_TOKEN"],
                         "Content-Type": "application/octet-stream", "Accept": "application/vnd.github+json",
                         "X-GitHub-Api-Version": "2022-11-28"},
            )
            with urllib.request.urlopen(request, timeout=300) as response:
                asset = json.load(response)
            require(asset["size"] == len(data) and asset.get("digest") == digest,
                    f"Uploaded asset differs: {name}")
            print(f"Uploaded and verified {name}", flush=True)
        release = api(release_path)
    manifest = json.loads((DIST / "verification.json").read_text())["packages"]
    for name, expected in manifest.items():
        matches = [a for a in release["assets"] if a["name"] == name and a["state"] == "uploaded"]
        require(len(matches) == 1, f"Release asset missing: {name}")
        require(matches[0]["size"] == expected["bytes"] and matches[0].get("digest") == "sha256:" + expected["sha256"], f"Release asset digest mismatch: {name}")
    if release["draft"]:
        gh("api", "--method", "PATCH", f"repos/{REPO}/{release_path}",
           "-F", "draft=false", "-f", "make_latest=true", "-f", "body=" + (DIST / "release-notes.zh-CN.md").read_text())
    tag = api(f"git/ref/tags/{TAG}")["object"]
    require(tag["type"] == "commit" and tag["sha"] == COMMIT, "Published tag targets a different commit")
    print(f"Published {TAG} with verified packages from full build {RUN}")


if __name__ == "__main__":
    {"check-run": check_run, "check-packages": check_packages, "publish": publish}[sys.argv[1]]()
