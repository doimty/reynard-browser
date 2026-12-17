"""Export/verify completed Gecko app inputs; never run mach or use checkpoints."""

import argparse
import hashlib
import io
import json
import os
from pathlib import Path, PurePosixPath
import plistlib
import re
import shutil
import struct
import subprocess
import tarfile
import urllib.error
import urllib.parse
import urllib.request
import zipfile


ROOT = Path(__file__).resolve().parents[3]
DIST = Path("engine/firefox/obj-aarch64-apple-ios/dist")
DEPS = [
    "browser/Reynard/ThirdParty/idevice/libidevice_ffi.a",
    "browser/Reynard/ThirdParty/ZIPFoundation/libZIPFoundation.a",
    "browser/Reynard/ThirdParty/ZIPFoundation/ZIPFoundation.swiftmodule",
]
ENGINE_INPUTS = [
    "engine/release.txt", "patches", "tools/development/build-gecko.sh",
    "tools/development/update-gecko.sh", "tools/development/apply-patches.sh",
    ".github/workflows/scripts/build_gecko.py", ".github/workflows/build-gecko.yml",
]


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def command(*args, cwd=ROOT):
    return subprocess.check_output(args, cwd=cwd, text=True).strip()


def sha256(path):
    digest = hashlib.sha256()
    with Path(path).open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def digest_json(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


def git_text(ref, path):
    return command("git", "show", f"{ref}:{path}")


def source_inputs(ref):
    # Tree/blob identities include paths, additions and deletions, but exclude browser UI.
    entries = command("git", "ls-tree", "-r", ref, "--", *ENGINE_INPUTS).splitlines()
    require(entries, "Missing Gecko build inputs")
    gitlink = command("git", "ls-tree", ref, "engine/firefox").split()
    require(len(gitlink) == 4 and gitlink[0] == "160000", "Missing engine gitlink")
    return {
        "engine_release": git_text(ref, "engine/release.txt"),
        "engine_commit": gitlink[2],
        "engine_inputs_sha256": digest_json(entries),
        # This script generates .mozconfig, including target, deployment, LTO and variant.
        "mozconfig_generator_sha256": hashlib.sha256(
            git_text(ref, "tools/development/build-gecko.sh").encode()
        ).hexdigest(),
        "deps_script_sha256": hashlib.sha256(
            git_text(ref, "tools/development/build-deps.sh").encode()
        ).hexdigest(),
    }


def toolchain():
    return {
        "xcode": command("xcodebuild", "-version"),
        "sdk_build": command("xcrun", "--sdk", "iphoneos", "--show-sdk-build-version"),
        "sdk_version": command("xcrun", "--sdk", "iphoneos", "--show-sdk-version"),
        "rust": command("rustc", "-Vv"),
    }


def compatibility(ref, variant, environment):
    require(variant == "standard", "Only the standard Gecko variant is supported")
    return {**source_inputs(ref), "variant": variant, "target": "aarch64-apple-ios",
            "toolchain": environment}


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def api(path, binary=False):
    url = f"https://api.github.com/repos/{os.environ['GITHUB_REPOSITORY']}/{path}"
    req = urllib.request.Request(url, headers={
        "Authorization": "Bearer " + os.environ["GH_TOKEN"],
        "Accept": "application/vnd.github+json", "X-GitHub-Api-Version": "2022-11-28",
    })
    try:
        response = urllib.request.build_opener(NoRedirect).open(req, timeout=60)
    except urllib.error.HTTPError as exc:
        if exc.code != 302:
            raise
        # Signed download redirects must not receive the GitHub bearer token.
        response = urllib.request.urlopen(exc.headers["Location"], timeout=120)
    with response:
        data = response.read()
    return data if binary else json.loads(data)


def all_pages(path, field):
    result = []
    separator = "&" if "?" in path else "?"
    for page in range(1, 101):
        data = api(f"{path}{separator}per_page=100&page={page}")[field]
        result.extend(data)
        if len(data) < 100:
            return result
    raise RuntimeError("Unexpectedly large API result")


def output(name, value):
    with open(os.environ["GITHUB_OUTPUT"], "a") as stream:
        stream.write(f"{name}={value}\n")


def write_json(path, value):
    Path(path).write_text(json.dumps(value, indent=2, sort_keys=True) + "\n")


def uuid(binary):
    require(binary[:4] == b"\xcf\xfa\xed\xfe", "Expected a thin arm64 Mach-O")
    offset = 32
    for _ in range(struct.unpack_from("<I", binary, 16)[0]):
        kind, size = struct.unpack_from("<II", binary, offset)
        require(size >= 8 and offset + size <= len(binary), "Invalid Mach-O command")
        if kind == 0x1B:
            return binary[offset + 8:offset + 24].hex()
        offset += size
    raise RuntimeError("Mach-O build UUID missing")


def legacy_evidence(run, environment, variant):
    jobs = all_pages(f"actions/runs/{run['id']}/attempts/{run['run_attempt']}/jobs", "jobs")
    job = next(j for j in jobs if j["conclusion"] == "success" and "Compile Gecko" in j["name"])
    log = api(f"actions/jobs/{job['id']}/logs", binary=True).decode(errors="replace")
    rust = re.findall(r"Z (rustc \S+ \([^)]+\))\r?$", log, re.MULTILINE)
    require(environment["rust"].splitlines()[0] in rust, "Source Gecko Rust version differs")
    require("HEAD is now at " + source_inputs(run["head_sha"])["engine_commit"][:10] in log,
            "Source log does not prove the expected Gecko commit")
    artifacts = all_pages(f"actions/runs/{run['id']}/artifacts", "artifacts")
    artifact = next(a for a in artifacts if a["name"] == "Reynard-TrollStore.tipa" and not a["expired"])
    outer_bytes = api(f"actions/artifacts/{artifact['id']}/zip", binary=True)
    with zipfile.ZipFile(io.BytesIO(outer_bytes)) as outer:
        package = outer.read("Reynard-TrollStore.tipa")
    with zipfile.ZipFile(io.BytesIO(package)) as archive:
        info = plistlib.loads(archive.read("Payload/Reynard.app/Info.plist"))
        require(info["CFBundleVersion"] == run["head_sha"][:7], "Source app commit mismatch")
        require(info["DTXcodeBuild"] in environment["xcode"], "Source Xcode build differs")
        require(info["DTSDKBuild"] == environment["sdk_build"], "Source iOS SDK build differs")
        runtime = {}
        prefix = "Payload/Reynard.app/Frameworks/"
        for name in archive.namelist():
            relative = name.removeprefix(prefix)
            if name.startswith(prefix) and "/" not in relative and (
                relative == "XUL" or relative.endswith(".dylib") and not relative.startswith("libswift")
            ):
                runtime[relative] = uuid(archive.read(name))
    return {
        "mode": "legacy-completed-cache", "repository": os.environ["GITHUB_REPOSITORY"],
        "run_id": run["id"], "run_attempt": run["run_attempt"], "commit": run["head_sha"],
        "job_id": job["id"], "runtime_uuids": runtime,
        "source_tipa_artifact_id": artifact["id"],
        "source_tipa_sha256": hashlib.sha256(package).hexdigest(),
        "mozconfig_evidence": "reconstructed from exact source build script; completed cache has no objdir",
        "variant": variant,
    }


def checked_zip_extract(data, destination):
    with zipfile.ZipFile(io.BytesIO(data)) as archive:
        for item in archive.infolist():
            require(PurePosixPath(item.filename).name == item.filename,
                    "Reusable artifact must contain only flat files")
            require(item.filename in {"gecko-dist.tar", "app-deps.tar", "gecko-provenance.json"},
                    "Unexpected reusable artifact file")
            archive.extract(item, destination)


def prepare(args):
    require(re.fullmatch(r"[1-9][0-9]*", args.run_id), "Expected a numeric successful source run ID")
    run = api(f"actions/runs/{args.run_id}")
    require(run["status"] == "completed" and run["conclusion"] == "success", "Source run did not succeed")
    require(run["repository"]["full_name"] == os.environ["GITHUB_REPOSITORY"], "Source repository mismatch")
    environment = toolchain()
    current = compatibility("HEAD", args.variant, environment)
    bundle = Path(args.bundle)
    bundle.mkdir(parents=True, exist_ok=True)
    require(re.fullmatch(r"[0-9a-f]{40}", run["head_sha"]), "Invalid source SHA")
    subprocess.run(["git", "fetch", "--depth=1", "origin", run["head_sha"]], cwd=ROOT, check=True)
    if args.artifact:
        artifacts = all_pages(f"actions/runs/{run['id']}/artifacts", "artifacts")
        matches = [a for a in artifacts if str(a["id"]) == args.artifact or a["name"] == args.artifact]
        require(len(matches) == 1 and not matches[0]["expired"], "Artifact missing, ambiguous or expired")
        artifact = matches[0]
        archive = api(f"actions/artifacts/{artifact['id']}/zip", binary=True)
        require(artifact.get("digest") == "sha256:" + hashlib.sha256(archive).hexdigest(),
                "GitHub artifact digest mismatch")
        checked_zip_extract(archive, bundle)
        manifest = json.loads((bundle / "gecko-provenance.json").read_text())
        require(manifest["schema"] == 1 and manifest["kind"] == "completed-gecko-app-inputs", "Not a completed dist")
        require(manifest["compatibility"] == current, "Gecko compatibility mismatch; perform a new engine build")
        require(manifest["compatibility_key"] == digest_json(current), "Compatibility key mismatch")
        require(manifest["export"]["run_id"] == run["id"], "Artifact producer run mismatch")
        require(manifest["export"]["commit"] == run["head_sha"], "Artifact producer commit mismatch")
        require(manifest["export"]["repository"] == os.environ["GITHUB_REPOSITORY"], "Artifact producer repository mismatch")
        require(set(manifest["files"]) == {"gecko-dist.tar", "app-deps.tar"}, "Incomplete app-build input bundle")
        for filename, entry in manifest["files"].items():
            require(filename in {"gecko-dist.tar", "app-deps.tar"}, "Invalid manifest path")
            require(sha256(bundle / filename) == entry["sha256"], "Artifact checksum mismatch: " + filename)
        evidence = {"mode": "artifact", "run_id": run["id"], "artifact_id": artifact["id"],
                    "artifact_digest": artifact.get("digest"), "origin": manifest["source"]}
        output("mode", "artifact")
    else:
        # A PR can read its base branch cache; a feature-branch dispatch cannot.
        require(os.environ.get("GITHUB_EVENT_NAME") == "pull_request", "Legacy cache export requires a PR against its cache branch")
        require(source_inputs(run["head_sha"]) == source_inputs("HEAD"), "Source engine/dependency build inputs changed")
        key = f"gecko-dist-{run['id']}-{args.variant}"
        caches = api("actions/caches?" + urllib.parse.urlencode({"key": key}))["actions_caches"]
        matches = [c for c in caches if c["key"] == key and c["ref"] == "refs/heads/" + os.environ["GITHUB_BASE_REF"]]
        require(len(matches) == 1, "Completed Gecko cache unavailable in PR base; use a new completed dist artifact")
        evidence = legacy_evidence(run, environment, args.variant)
        evidence["cache"] = matches[0]
        output("mode", "legacy-cache")
        output("cache_key", key)
    write_json(bundle / "prepared.json", {"compatibility": current, "source": evidence})
    output("compatibility_key", digest_json(current))
    dependency_hash = hashlib.sha256((environment["rust"] + "\n" + environment["xcode"] + "\n" + environment["sdk_build"] + "\n").encode()).hexdigest()
    dependency_script = subprocess.check_output(["git", "show", "HEAD:tools/development/build-deps.sh"], cwd=ROOT)
    script_hash = hashlib.sha256(hashlib.sha256(dependency_script).digest()).hexdigest()
    output("deps_key", "app-deps-" + dependency_hash + "-" + script_hash)
    print("Verified source run", run["id"], "compatibility", digest_json(current))


def extract_tar(path):
    with tarfile.open(path) as archive:
        for member in archive.getmembers():
            name = PurePosixPath(member.name)
            require(not name.is_absolute() and ".." not in name.parts, "Unsafe dist path")
            allowed = str(name).startswith(str(DIST) + "/") or str(name) == str(DIST)
            allowed |= str(name).startswith("engine/firefox/toolkit/mozapps/extensions/default-theme")
            allowed |= any(str(name) == dep or str(name).startswith(dep + "/") for dep in DEPS)
            require(allowed and (member.isfile() or member.isdir()), "Unexpected dist entry: " + member.name)
        archive.extractall(ROOT, filter="data")


def restore(args):
    bundle = Path(args.bundle)
    if not (bundle / "gecko-dist.tar").exists():
        shutil.copyfile(args.cache_archive, bundle / "gecko-dist.tar")
    extract_tar(bundle / "gecko-dist.tar")
    if (bundle / "app-deps.tar").exists():
        extract_tar(bundle / "app-deps.tar")
    prepared = json.loads((bundle / "prepared.json").read_text())
    source = prepared["source"]
    if source["mode"] == "legacy-completed-cache":
        for name, expected in source["runtime_uuids"].items():
            require(uuid((ROOT / DIST / "bin" / name).read_bytes()) == expected,
                    "Cached runtime does not match successful source package: " + name)
    require((ROOT / DIST / "include/GeckoView").is_dir(), "Gecko generated headers missing")
    module = ROOT / DIST / "bin/modules/addons/AddonSettings.sys.mjs"
    for name in ("REQUIRE_SIGNING", "LANGPACKS_REQUIRE_SIGNING"):
        require(module.read_text().count(f'makeConstant("{name}", false)') == 1,
                "Unsigned add-ons patch missing: " + name)
    print("Restored complete app-build dist: bin, generated include, default-theme")


def export_bundle(args):
    bundle = Path(args.bundle)
    for path in DEPS:
        require((ROOT / path).exists(), "Third-party build input missing: " + path)
    with tarfile.open(bundle / "app-deps.tar", "w", dereference=True) as archive:
        for path in DEPS:
            archive.add(ROOT / path, arcname=path)
    prepared = json.loads((bundle / "prepared.json").read_text())
    manifest = {
        "schema": 1, "kind": "completed-gecko-app-inputs", **prepared,
        "compatibility_key": digest_json(prepared["compatibility"]),
        "export": {"repository": os.environ["GITHUB_REPOSITORY"], "run_id": int(os.environ["GITHUB_RUN_ID"]),
                   "run_attempt": int(os.environ["GITHUB_RUN_ATTEMPT"]), "commit": command("git", "rev-parse", "HEAD")},
        "files": {filename: {"sha256": sha256(bundle / filename), "bytes": (bundle / filename).stat().st_size}
                  for filename in ("gecko-dist.tar", "app-deps.tar")},
    }
    write_json(bundle / "gecko-provenance.json", manifest)
    print("Exported reusable Gecko/dependency bundle", manifest["compatibility_key"])


def verify_packages(args):
    manifest = json.loads((Path(args.bundle) / "gecko-provenance.json").read_text())
    source_strings = json.loads((ROOT / "browser/Reynard/Resources/Localizable.xcstrings").read_text())["strings"]
    localized = {key for key, value in source_strings.items() if "zh-Hans" in value.get("localizations", {})}
    require(len(localized) == 551, "Expected exactly 551 translated zh-Hans entries")
    packages = {}
    for filename in ("Reynard.ipa", "Reynard-TrollStore.tipa"):
        path = ROOT / "dist" / filename
        with zipfile.ZipFile(path) as archive:
            require(archive.testzip() is None, "Corrupt package")
            info = plistlib.loads(archive.read("Payload/Reynard.app/Info.plist"))
            helper = plistlib.loads(archive.read("Payload/Reynard.app/PlugIns/Reynard Helper.appex/Info.plist"))
            require(info["CFBundleShortVersionString"] == "0.25.0.3", "Unexpected version")
            require(info["CFBundleVersion"] == command("git", "rev-parse", "--short=7", "HEAD"), "App commit mismatch")
            require(info.get("CFBundleDisplayName") == "Reynard", "Nightly/unexpected display name")
            require(info.get("CADisableMinimumFrameDurationOnPhone") is True and helper.get("CADisableMinimumFrameDurationOnPhone") is True, "120Hz plist flags missing")
            framework = "Payload/Reynard.app/Frameworks/"
            xul = archive.read(framework + "XUL")
            require(b"R120DisableHostPulse" in xul and b"sR120CompositorVsyncActive" in xul,
                    "120Hz host pulse/compositor markers missing")
            require(b"PageStatusBarController" in archive.read("Payload/Reynard.app/Reynard"), "Status bar prototype missing")
            strings = plistlib.loads(archive.read("Payload/Reynard.app/zh-Hans.lproj/Localizable.strings"))
            plurals = plistlib.loads(archive.read("Payload/Reynard.app/zh-Hans.lproj/Localizable.stringsdict"))
            require(localized <= strings.keys() | plurals.keys(), "Compiled zh-Hans strings/plurals missing")
            module = archive.read(framework + "GeckoView.framework/Frameworks/modules/addons/AddonSettings.sys.mjs").decode()
            require(all(module.count(f'makeConstant("{name}", false)') == 1 for name in ("REQUIRE_SIGNING", "LANGPACKS_REQUIRE_SIGNING")), "Packaged add-on patch missing")
        packages[filename] = {"sha256": sha256(path), "bytes": path.stat().st_size,
                              "version": info["CFBundleShortVersionString"], "build": info["CFBundleVersion"],
                              "zh_Hans_translated": len(localized), "gecko_uuid": uuid(xul)}
    provenance = {"schema": 1, "app_commit": command("git", "rev-parse", "HEAD"),
                  "run_id": int(os.environ["GITHUB_RUN_ID"]), "packages": packages, "gecko": manifest}
    write_json(ROOT / "dist/app-only-provenance.json", provenance)
    (ROOT / "dist/SHA256SUMS").write_text("".join(f"{value['sha256']}  {name}\n" for name, value in packages.items()))
    print(json.dumps(packages, indent=2))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["prepare", "restore", "export", "verify-packages"])
    parser.add_argument("--bundle", required=True)
    parser.add_argument("--run-id")
    parser.add_argument("--artifact", default="")
    parser.add_argument("--variant", default="standard")
    parser.add_argument("--cache-archive")
    args = parser.parse_args()
    {"prepare": prepare, "restore": restore, "export": export_bundle, "verify-packages": verify_packages}[args.action](args)


if __name__ == "__main__":
    main()
