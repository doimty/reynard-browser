"""Reuse only completed branch Gecko caches with identical engine build inputs."""
import hashlib
import io
import json
import os
from pathlib import Path
import plistlib
import struct
import subprocess
import sys
import zipfile


ENGINE_INPUTS = (
    "engine", "patches", "tools/development/build-gecko.sh",
    "tools/development/update-gecko.sh", "tools/development/apply-patches.sh",
    ".github/workflows/scripts/build_gecko.py", ".github/workflows/build-gecko.yml",
)


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def command(*args):
    return subprocess.check_output(args, text=True).strip()


def api(path):
    return json.loads(command("gh", "api", f"repos/{os.environ['GITHUB_REPOSITORY']}/{path}"))


def same_inputs(commit):
    return not command("git", "diff", "--name-only", commit, "HEAD", "--", *ENGINE_INPUTS)


def runtime_identity(binary):
    # App packaging re-signs the engine. Compare UUID and every file-backed section,
    # excluding mutable Mach-O load commands and the __LINKEDIT signature region.
    require(binary[:4] == b"\xcf\xfa\xed\xfe", "Expected thin arm64 Mach-O")
    require(struct.unpack_from("<I", binary, 4)[0] == 0x100000C, "Expected arm64")
    count, command_bytes = struct.unpack_from("<II", binary, 16)
    offset = 32
    identity = {"sections": {}}
    for _ in range(count):
        kind, size = struct.unpack_from("<II", binary, offset)
        require(size >= 8 and offset + size <= 32 + command_bytes, "Invalid Mach-O command")
        if kind == 0x1B:
            identity["uuid"] = binary[offset + 8:offset + 24].hex()
        elif kind == 0x19:
            name = binary[offset + 8:offset + 24].rstrip(b"\0").decode()
            count_sections = struct.unpack_from("<I", binary, offset + 64)[0]
            require(72 + count_sections * 80 <= size, "Invalid Mach-O section list")
            for index in range(count_sections):
                section = offset + 72 + index * 80
                section_name = binary[section:section + 16].rstrip(b"\0").decode()
                address, length, file_offset = struct.unpack_from("<QQI", binary, section + 32)
                flags = struct.unpack_from("<I", binary, section + 64)[0]
                if name == "__LINKEDIT" or flags & 0xFF in (1, 0xC, 0x12):
                    continue  # Zero-fill sections have no file data.
                require(file_offset + length <= len(binary), "Invalid Mach-O section")
                data = binary[file_offset:file_offset + length]
                identity["sections"][name + "/" + section_name] = {
                    "address": address, "bytes": length, "sha256": hashlib.sha256(data).hexdigest(),
                }
        offset += size
    require("uuid" in identity and "__TEXT/__text" in identity["sections"], "Incomplete runtime identity")
    return identity


def has_dist_artifact(run_id, variant="standard"):
    artifacts = api(f"actions/runs/{run_id}/artifacts?per_page=100")["artifacts"]
    return any(a["name"] == f"gecko-dist-{variant}" and not a["expired"] for a in artifacts)


def resolve():
    # A cache is only restorable from the run's own branch or the default
    # branch. Other branches' engines (the nightly runs on main, the source
    # builds on zh-hans/upstream-main) are reused through the gecko-dist
    # artifact instead, which build-app.yml downloads by run id.
    readable = {os.environ.get("GITHUB_REF", ""), "refs/heads/" + json.loads(command("gh", "api", f"repos/{os.environ['GITHUB_REPOSITORY']}"))["default_branch"]}
    runs = api("actions/workflows/build.yml/runs?event=push&status=success&branch=zh-hans%2Fupstream-main&per_page=30")
    for run in runs["workflow_runs"]:
        if not same_inputs(run["head_sha"]):
            continue
        key = f"gecko-dist-{run['id']}-standard"
        caches = api(f"actions/caches?key={key}")["actions_caches"]
        cached = [c for c in caches if c["key"] == key and c["ref"] in readable]
        source = "cache" if len(cached) == 1 else "artifact" if has_dist_artifact(run["id"]) else None
        if source:
            with open(os.environ["GITHUB_OUTPUT"], "a") as stream:
                stream.write(f"run_id={run['id']}\n")
            print(f"Reuse completed Gecko from {run['id']} at {run['head_sha']} via {source}; engine inputs identical")
            return
        print(f"Skip {run['id']}: Gecko dist not reachable from {os.environ.get('GITHUB_REF')} (cache on another branch, no artifact)")
    print("No compatible completed Gecko cache; perform full engine build")


def download_artifact(artifact):
    raw = subprocess.check_output(["gh", "api", f"repos/{os.environ['GITHUB_REPOSITORY']}/actions/artifacts/{artifact['id']}/zip"])
    require(artifact.get("digest") == "sha256:" + hashlib.sha256(raw).hexdigest(), "Artifact digest differs: " + artifact["name"])
    return raw


def engine_origin(run_id, max_hops=10):
    # A source build may itself have reused Gecko from an earlier build (its
    # Compile Gecko jobs are then skipped). Follow each build's verified
    # gecko-reuse-evidence back to the build that really compiled Gecko,
    # checking every hop is a successful branch push build with identical
    # engine inputs. Returns the run ids from the source back to the origin.
    chain = []
    current = str(run_id)
    for _ in range(max_hops):
        require(current.isdecimal() and current not in chain, "Invalid Gecko reuse chain")
        chain.append(current)
        run = api(f"actions/runs/{current}")
        require((run["status"], run["conclusion"]) == ("completed", "success"), f"Chain build {current} did not succeed")
        require(run["head_branch"] == "zh-hans/upstream-main" and run["event"] == "push", f"Chain build {current} is not a branch push build")
        require(run["path"] == ".github/workflows/build.yml", f"Chain build {current} has unexpected workflow")
        subprocess.run(["git", "fetch", "--depth=1", "origin", run["head_sha"]], check=True)
        require(same_inputs(run["head_sha"]), f"Chain build {current} engine inputs differ")
        jobs = api(f"actions/runs/{current}/jobs?per_page=100")["jobs"]
        if any(j["conclusion"] == "success" and "Compile Gecko" in j["name"] for j in jobs):
            print("Gecko reuse chain: " + " -> ".join(chain) + " (compiled)")
            return chain
        found = api(f"actions/runs/{current}/artifacts?per_page=100")["artifacts"]
        found = [a for a in found if a["name"] == "gecko-reuse-evidence" and not a["expired"]]
        require(len(found) == 1, f"No completed Gecko job or reuse evidence in {current}")
        with zipfile.ZipFile(io.BytesIO(download_artifact(found[0]))) as outer:
            evidence = json.loads(outer.read("gecko-reuse.json"))
        require(evidence.get("identical_engine_inputs") is True and evidence.get("source_commit"), f"Incomplete reuse evidence in {current}")
        require(evidence.get("app_commit") == run["head_sha"], f"Reuse evidence commit differs in {current}")
        current = str(evidence.get("source_run", ""))
    raise RuntimeError("Gecko reuse chain too long")


def verify():
    run_id = os.environ["GECKO_SOURCE_RUN"]
    require(run_id.isdecimal(), "Invalid Gecko source run")
    run = api(f"actions/runs/{run_id}")
    require((run["status"], run["conclusion"]) == ("completed", "success"), "Source build did not succeed")
    require(run["head_branch"] == "zh-hans/upstream-main" and run["event"] == "push", "Expected branch push build")
    require(run["path"] == ".github/workflows/build.yml", "Unexpected source workflow")
    subprocess.run(["git", "fetch", "--depth=1", "origin", run["head_sha"]], check=True)
    require(same_inputs(run["head_sha"]), "Engine build inputs differ")
    chain = engine_origin(run_id)
    artifacts = api(f"actions/runs/{run_id}/artifacts?per_page=100")["artifacts"]
    artifacts = [a for a in artifacts if a["name"] == "Reynard-TrollStore.tipa" and not a["expired"]]
    if len(artifacts) != 1:
        # The cache source run's package artifact may have been deleted
        # (Actions storage cleanup) while its Gecko cache remains. Fall
        # back to the newest successful branch build with identical engine
        # inputs that still has its package; that package was itself
        # verified against this cache when it was built, so comparing the
        # cached runtime against it preserves the chain of trust.
        runs = api("actions/workflows/build.yml/runs?event=push&status=success&branch=zh-hans%2Fupstream-main&per_page=30")
        for candidate in runs["workflow_runs"]:
            if candidate["id"] == int(run_id):
                continue
            subprocess.run(["git", "fetch", "--depth=1", "origin", candidate["head_sha"]], check=True)
            if not same_inputs(candidate["head_sha"]):
                continue
            found = api(f"actions/runs/{candidate['id']}/artifacts?per_page=100")["artifacts"]
            found = [a for a in found if a["name"] == "Reynard-TrollStore.tipa" and not a["expired"]]
            if len(found) == 1:
                print(f"Source package missing; verifying against build {candidate['id']} at {candidate['head_sha']}")
                run = candidate
                artifacts = found
                break
    require(len(artifacts) == 1, "Missing source package")
    artifact = artifacts[0]
    raw = download_artifact(artifact)
    with zipfile.ZipFile(io.BytesIO(raw)) as outer:
        package = outer.read("Reynard-TrollStore.tipa")
    checked = {}
    with zipfile.ZipFile(io.BytesIO(package)) as archive:
        prefix = "Payload/Reynard.app/"
        info = plistlib.loads(archive.read(prefix + "Info.plist"))
        require(info["CFBundleVersion"] == run["head_sha"][:7], "Source package commit differs")
        require(info["DTXcodeBuild"] in command("xcodebuild", "-version"), "Xcode build differs")
        require(info["DTSDKBuild"] == command("xcrun", "--sdk", "iphoneos", "--show-sdk-build-version"), "SDK build differs")
        dist = Path("engine/firefox/obj-aarch64-apple-ios/dist")
        require((dist / "include/GeckoView").is_dir(), "Generated Gecko headers missing")
        # Check every non-Swift engine binary, including the JIT changes.
        for name in archive.namelist():
            relative = name.removeprefix(prefix + "Frameworks/")
            if name.startswith(prefix + "Frameworks/") and "/" not in relative and (
                relative == "XUL" or relative.endswith(".dylib") and not relative.startswith("libswift")
            ):
                expected = runtime_identity(archive.read(name))
                actual = runtime_identity((dist / "bin" / relative).read_bytes())
                require(actual == expected, "Cached runtime differs from successful package: " + relative)
                checked[relative] = actual
        require("XUL" in checked, "Missing XUL comparison")
        module = "modules/addons/AddonSettings.sys.mjs"
        require(archive.read(prefix + "Frameworks/GeckoView.framework/Frameworks/" + module) == (dist / "bin" / module).read_bytes(), "Extension settings differ")
    evidence = {"source_run": run_id, "source_commit": run["head_sha"],
                "app_commit": command("git", "rev-parse", "HEAD"), "identical_engine_inputs": True,
                "reuse_chain": chain, "engine_origin_run": chain[-1],
                "source_artifact_id": artifact["id"], "source_artifact_digest": artifact["digest"],
                "runtime_identity": checked, "xcode_build": info["DTXcodeBuild"], "sdk_build": info["DTSDKBuild"]}
    Path(os.environ["RUNNER_TEMP"], "gecko-reuse.json").write_text(json.dumps(evidence, indent=2) + "\n")
    print(json.dumps(evidence, indent=2))


if __name__ == "__main__":
    {"resolve": resolve, "verify": verify}[sys.argv[1]]()
