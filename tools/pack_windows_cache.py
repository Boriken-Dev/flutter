"""Build the Flutter engine cache of this Windows machine (x64 or ARM64) and push it as an image of files.

Usage: python tools/pack_windows_cache.py --arch amd64|arm64 --rev SHA --engine HASH --tree DIR --out DIR [--push]

Windows containers do not run on ARM64, and a cache needs none, so this image is made without a container: the framework at the pinned
mirror commit is cloned, `flutter precache --windows --web` fills its bin/cache from the engine release (served from
--tree, the only address the tool is given), a sample app is built with the storage address set to a dead port, and
bin/cache becomes the one layer of a Windows-format image (members under `Files/`, the path the x64 image keeps its
cache at). The image holds files only; it cannot be started. `build.py oci pull` of the pin's tooling reads it.
The Flutter version is written to --out/version.txt for the index job.
"""
import argparse
import gzip
import hashlib
import http.client
import json
import os
import shutil
import socket
import subprocess
import sys
import tarfile
import threading
import time
import urllib.parse
import urllib.request
import base64
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
REGISTRY = "ghcr.io"
REPOSITORY = "boriken-dev/flutter-cache-windows"
MIRROR = "https://github.com/Boriken-Dev/flutter.git"
PORT = 8765
DEAD = "http://127.0.0.1:9"
# The cache's place in the x64 image, so one `engine_image_path` serves both.
PREFIX = "Files/Users/ContainerUser/sdks/flutter/bin/cache"
# The tool's snapshot names the folder it was made in; the installer builds its own.
LEFT_OUT = {"flutter_tools.snapshot", "flutter_tools.stamp"}
LAYER = "application/vnd.docker.image.rootfs.diff.tar.gzip"
CONFIG = "application/vnd.docker.container.image.v1+json"
MANIFEST = "application/vnd.docker.distribution.manifest.v2+json"


def run(cmd, **kw):
    print("+ " + " ".join(map(str, cmd))[:400], flush=True)
    r = subprocess.run(cmd, **kw)
    if r.returncode:
        sys.exit(f"pack: {cmd[0]} failed ({r.returncode})")
    return r


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            h.update(block)
    return h.hexdigest()


def pack_layer(cache, tar_path):
    """A Windows layer of the cache folder; returns the digest of the tar (the diff id)."""
    cache = Path(cache)
    with tarfile.open(tar_path, "w", format=tarfile.PAX_FORMAT) as tar:
        parts = PREFIX.split("/")
        for i in range(1, len(parts) + 1):
            info = tarfile.TarInfo("/".join(parts[:i]))
            info.type = tarfile.DIRTYPE
            info.mode = 0o755
            tar.addfile(info)
        info = tarfile.TarInfo("Hives")
        info.type = tarfile.DIRTYPE
        info.mode = 0o755
        tar.addfile(info)
        for path in sorted(cache.rglob("*")):
            rel = path.relative_to(cache)
            if len(rel.parts) == 1 and rel.name in LEFT_OUT:
                continue
            info = tar.gettarinfo(str(path), f"{PREFIX}/{rel.as_posix()}")
            info.uid = info.gid = 0
            info.uname = info.gname = ""
            info.mode = 0o755 if path.is_dir() else 0o644
            if info.isreg():
                with open(path, "rb") as f:
                    tar.addfile(info, f)
            else:
                tar.addfile(info)
    return sha256_file(tar_path)


def gzip_file(src, dst):
    with open(src, "rb") as i, open(dst, "wb") as o:
        with gzip.GzipFile(fileobj=o, mode="wb", mtime=0, compresslevel=6) as z:
            shutil.copyfileobj(i, z, 1 << 20)


def flutter_name(arch):
    return "arm64" if arch == "arm64" else "x64"


def image_config(diff_id, rev, description, arch):
    return {
        "architecture": arch,
        "os": "windows",
        "config": {"Labels": {
            "org.opencontainers.image.source": "https://github.com/Boriken-Dev/flutter",
            "org.opencontainers.image.description": description,
            "org.opencontainers.image.revision": rev,
        }},
        "rootfs": {"type": "layers", "diff_ids": [f"sha256:{diff_id}"]},
        "history": [{"created_by": "tools/pack_windows_cache.py: bin/cache after flutter precache --windows --web", "comment": description}],
    }


class Registry:
    def __init__(self, user, password):
        self.auth = base64.b64encode(f"{user}:{password}".encode()).decode()
        url = f"https://{REGISTRY}/token?service={REGISTRY}&scope=repository:{REPOSITORY}:push,pull"
        req = urllib.request.Request(url, headers={"Authorization": f"Basic {self.auth}"})
        with urllib.request.urlopen(req) as r:
            self.token = json.load(r)["token"]

    def request(self, method, path_or_url, body=None, headers=None, length=None):
        url = path_or_url if path_or_url.startswith("https://") else f"https://{REGISTRY}{path_or_url}"
        u = urllib.parse.urlsplit(url)
        conn = http.client.HTTPSConnection(u.netloc, timeout=600)
        h = {"Authorization": f"Bearer {self.token}", **(headers or {})}
        if length is not None:
            h["Content-Length"] = str(length)
        conn.request(method, u.path + ("?" + u.query if u.query else ""), body=body, headers=h)
        r = conn.getresponse()
        data = r.read()
        return r.status, dict(r.getheaders()), data

    def blob_exists(self, digest):
        status, _, _ = self.request("HEAD", f"/v2/{REPOSITORY}/blobs/{digest}")
        return status == 200

    def push_blob(self, digest, path):
        if self.blob_exists(digest):
            print(f"pack: blob {digest[:19]} is there", flush=True)
            return
        size = os.path.getsize(path)
        status, headers, data = self.request("POST", f"/v2/{REPOSITORY}/blobs/uploads/", length=0)
        if status != 202:
            sys.exit(f"pack: upload start refused ({status}): {data[:300]!r}")
        location = {k.lower(): v for k, v in headers.items()}["location"]
        if location.startswith("/"):
            location = f"https://{REGISTRY}{location}"
        with open(path, "rb") as f:
            status, headers, data = self.request("PATCH", location, body=f, headers={"Content-Type": "application/octet-stream"}, length=size)
        if status != 202:
            sys.exit(f"pack: upload of {size} bytes refused ({status}): {data[:300]!r}")
        location = {k.lower(): v for k, v in headers.items()}["location"]
        if location.startswith("/"):
            location = f"https://{REGISTRY}{location}"
        sep = "&" if "?" in location else "?"
        status, _, data = self.request("PUT", f"{location}{sep}digest={urllib.parse.quote(digest)}", length=0)
        if status != 201:
            sys.exit(f"pack: upload commit refused ({status}): {data[:300]!r}")
        print(f"pack: pushed blob {digest[:19]} ({size} bytes)", flush=True)

    def push_manifest(self, tag, manifest_bytes):
        status, _, data = self.request("PUT", f"/v2/{REPOSITORY}/manifests/{tag}", body=manifest_bytes,
                                       headers={"Content-Type": MANIFEST}, length=len(manifest_bytes))
        if status not in (200, 201):
            sys.exit(f"pack: manifest {tag} refused ({status}): {data[:300]!r}")
        print(f"pack: pushed {REGISTRY}/{REPOSITORY}:{tag}", flush=True)


def flutter_json(flutter, env):
    r = subprocess.run([flutter, "--version", "--machine"], capture_output=True, text=True, encoding="utf-8", errors="replace", env=env)
    try:
        return json.loads(r.stdout[r.stdout.index("{"):r.stdout.rindex("}") + 1])
    except ValueError:
        sys.exit(f"pack: flutter --version:\n{r.stdout[-800:]}{r.stderr[-800:]}")


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--rev", required=True, help="the mirror commit, 40 hex")
    ap.add_argument("--engine", required=True)
    ap.add_argument("--arch", required=True, choices=("amd64", "arm64"), help="the architecture of this runner, as the image names it")
    ap.add_argument("--tree", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--sdk", default="C:\\fl", help="where the framework is cloned (short: Windows paths)")
    ap.add_argument("--push", action="store_true")
    a = ap.parse_args()

    short = a.rev[:10]
    arch = a.arch
    flutter_arch = flutter_name(arch)
    out = Path(a.out)
    out.mkdir(parents=True, exist_ok=True)
    log = out / "served.log"
    log.unlink(missing_ok=True)
    sdk = Path(a.sdk)

    run([sys.executable, str(ROOT / "tools" / "flutter_artifacts.py"), "fetch-tree", a.tree, a.engine])
    srv = subprocess.Popen([sys.executable, str(ROOT / "tools" / "flutter_artifacts.py"), "serve", "--offline", "--dir", a.tree,
                            "--log", str(log), "--bind", "127.0.0.1", "--port", str(PORT)], stdout=subprocess.PIPE, text=True)
    threading.Thread(target=lambda: [print("  serve: " + l.rstrip(), flush=True) for l in srv.stdout], daemon=True).start()
    try:
        for _ in range(50):
            try:
                socket.create_connection(("127.0.0.1", PORT), timeout=1).close()
                break
            except OSError:
                if srv.poll() is not None:
                    sys.exit("pack: the artifact server exited")
                time.sleep(0.2)
        else:
            sys.exit("pack: the artifact server did not start")

        if sdk.exists():
            shutil.rmtree(sdk)
        run(["git", "-c", "core.autocrlf=false", "-c", "core.longpaths=true", "clone", "--quiet", "--filter=blob:none", "--no-tags",
             "--branch", "main", "--single-branch", MIRROR, str(sdk)])
        run(["git", "config", "--global", "--add", "safe.directory", "*"])
        run(["git", "-C", str(sdk), "config", "core.autocrlf", "false"])
        run(["git", "-C", str(sdk), "config", "core.longpaths", "true"])
        run(["git", "-C", str(sdk), "checkout", "--quiet", "-B", "main", a.rev])
        run(["git", "-C", str(sdk), "fetch", "--quiet", "--no-tags", "origin", "+refs/tags/*:refs/tags/*"])

        flutter = str(sdk / "bin" / "flutter.bat")
        base = {**os.environ, "FLUTTER_GIT_URL": MIRROR, "CI": "true", "FLUTTER_SUPPRESS_ANALYTICS": "true", "DART_SUPPRESS_ANALYTICS": "true"}
        env = {**base, "FLUTTER_STORAGE_BASE_URL": f"http://127.0.0.1:{PORT}"}
        dead = {**base, "FLUTTER_STORAGE_BASE_URL": DEAD}
        run([flutter, "--version"], env=env)
        run([str(sdk / "bin" / "cache" / "dart-sdk" / "bin" / "dart.exe"), "--disable-analytics"], env=env)
        run([flutter, "config", "--no-cli-animations", "--no-analytics", "--no-enable-android", "--enable-web", "--no-enable-linux-desktop",
             "--no-enable-fuchsia", "--no-enable-custom-devices", "--no-enable-ios", "--no-enable-macos-desktop", "--enable-windows-desktop"], env=env)
        run([flutter, "precache", "--windows", "--web"], env=env)
        stamp = (sdk / "bin" / "cache" / "engine.stamp").read_text().strip()
        want = (sdk / "bin" / "internal" / "engine.version").read_text().strip()
        if stamp != want or want != a.engine:
            sys.exit(f"pack: engine.stamp {stamp}, engine.version {want}, wanted {a.engine}")
        for need in ("flutter_web_sdk", "dart-sdk", f"artifacts/engine/windows-{flutter_arch}"):
            if not (sdk / "bin" / "cache" / need).exists():
                sys.exit(f"pack: bin/cache has no {need}")
        info = flutter_json(flutter, env)
        print(f"pack: flutter {info.get('frameworkVersion')} engine {info.get('engineContentHash')} dart {info.get('dartSdkVersion')}", flush=True)
        if info.get("engineContentHash") != a.engine:
            sys.exit(f"pack: the SDK reports engine {info.get('engineContentHash')}, not {a.engine}")
        (out / "version.txt").write_text(info["frameworkVersion"], encoding="utf-8", newline="\n")

        # A sample app built with the storage address dead: a fetch from outside would fail it.
        app = Path(os.environ.get("RUNNER_TEMP", str(out))) / "smoke"
        if app.exists():
            shutil.rmtree(app)
        app.mkdir(parents=True)
        run([flutter, "create", "smoke_app"], cwd=str(app), env=dead, stdout=subprocess.DEVNULL)
        run([flutter, "build", "windows"], cwd=str(app / "smoke_app"), env=dead)
        run([flutter, "build", "web"], cwd=str(app / "smoke_app"), env=dead)
        shutil.rmtree(app, ignore_errors=True)

        rows = [l.split("\t") for l in log.read_text(encoding="utf-8").splitlines() if l] if log.exists() else []
        misses = [r[3] for r in rows if r[0] == "MISS"]
        print(f"pack: served tree {len(rows)} requests, {len({r[3] for r in rows})} distinct paths, {len(misses)} missed")
        if misses:
            sys.exit("pack: a request missed the served tree: " + ", ".join(misses[:10]))
    finally:
        srv.terminate()

    tar_path, gz_path = out / "layer.tar", out / "layer.tar.gz"
    diff_id = pack_layer(sdk / "bin" / "cache", tar_path)
    gzip_file(tar_path, gz_path)
    tar_path.unlink()
    layer_digest = "sha256:" + sha256_file(gz_path)
    desc = (f"Flutter SDK cache (bin/cache: windows-{flutter_arch} engine, Dart SDK, web SDK) from Boriken-Dev/flutter at {short}, "
            f"engine {a.engine[:12]}; files only, made without a container")
    config = json.dumps(image_config(diff_id, a.rev, desc, arch), separators=(",", ":"), sort_keys=True).encode()
    config_digest = "sha256:" + hashlib.sha256(config).hexdigest()
    manifest = json.dumps({
        "schemaVersion": 2, "mediaType": MANIFEST,
        "config": {"mediaType": CONFIG, "size": len(config), "digest": config_digest},
        "layers": [{"mediaType": LAYER, "size": gz_path.stat().st_size, "digest": layer_digest}],
    }, separators=(",", ":")).encode()
    print(f"pack: layer {layer_digest} {gz_path.stat().st_size} bytes, config {config_digest}", flush=True)
    (out / "size.txt").write_text(str(gz_path.stat().st_size), encoding="utf-8", newline="\n")
    (out / "manifest.json").write_bytes(manifest)

    if a.push:
        user, token = os.environ.get("GITHUB_ACTOR"), os.environ.get("GITHUB_TOKEN")
        if not user or not token:
            sys.exit("pack: --push needs GITHUB_ACTOR and GITHUB_TOKEN")
        registry = Registry(user, token)
        registry.push_blob(layer_digest, gz_path)
        cfg_file = out / "config.json"
        cfg_file.write_bytes(config)
        registry.push_blob(config_digest, cfg_file)
        registry.push_manifest(f"{short}-{arch}", manifest)
        print("pack: manifest digest sha256:" + hashlib.sha256(manifest).hexdigest(), flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
