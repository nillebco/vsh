# /// script
# requires-python = ">=3.11"
# dependencies = ["truststore>=0.10"]
# ///
"""Provision the vnil Windows toolchain (windows/toolchain.toml). Driven by install.ps1.

  install [--optional]  download, verify and install every tool into
                        %VARDA_HOME%\\toolchains\\vnil\\<version>, then mark it current
  verify                download and hash-check every artifact without installing (any OS)
  paths                 print the host-side toolchain dirs, one per line (for a launcher's PATH)
  root                  print the installed toolchain's root folder

Idempotent: a tool is skipped when its marker exists, so a rerun only does what changed. A host
tool with `host_fallback` is skipped when that command is on the host PATH already.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import platform
import shutil
import subprocess
import tomllib
import urllib.request
import zipfile
from pathlib import Path

try:  # TLS-inspecting proxies: trust the OS certificate store
    import truststore

    truststore.inject_into_ssl()
except ImportError:
    pass

HERE = Path(__file__).resolve().parent


def log(msg: str) -> None:
    print(f"toolchain: {msg}", flush=True)


def rel(path: str) -> Path:
    return Path(*path.replace("\\", "/").split("/"))


class Toolchain:
    def __init__(self, manifest: Path, varda_home: Path):
        self.data = tomllib.loads(manifest.read_text(encoding="utf-8"))
        meta = self.data["toolchain"]
        self.version = meta["version"]
        self.base = varda_home / "toolchains" / meta["name"]
        self.root = self.base / self.version
        self.downloads = varda_home / "cache" / "downloads"
        self.markers = self.root / ".installed"

    def tools(self, with_optional: bool = True, side: str | None = None):
        for tool in self.data["toolchain"]["tools"]:
            if tool.get("optional") and not with_optional:
                continue
            if side and tool.get("side", "sandbox") != side:
                continue
            yield tool

    # --- download & verify ---------------------------------------------------------------

    def fetch(self, tool: dict) -> Path:
        url, expected = tool["url"], tool.get("sha256", "")
        if not expected:
            raise SystemExit(f"{tool['name']}: no sha256 in the manifest; refusing an unpinned artifact")
        self.downloads.mkdir(parents=True, exist_ok=True)
        target = self.downloads / f"{expected[:16]}-{url.rsplit('/', 1)[-1]}"
        if target.exists() and self._digest(target) == expected:
            return target
        log(f"{tool['name']}: downloading {url}")
        partial = target.with_name(target.name + ".partial")
        # curl.exe (System32 since Windows 10 1803) first: corporate proxies reset urllib mid-download.
        curl = shutil.which("curl.exe") or shutil.which("curl")
        try:
            if curl:
                subprocess.run([curl, "-fsSL", "--retry", "3", "-o", str(partial), url], check=True)
            else:
                with urllib.request.urlopen(url, timeout=300) as resp, partial.open("wb") as out:
                    shutil.copyfileobj(resp, out, length=1 << 20)
        except (OSError, subprocess.CalledProcessError) as exc:
            partial.unlink(missing_ok=True)
            raise SystemExit(f"{tool['name']}: download failed: {url}: {exc}") from None
        actual = self._digest(partial)
        if actual != expected:
            partial.unlink()
            raise SystemExit(f"{tool['name']}: sha256 mismatch for {url}\n  expected {expected}\n  got      {actual}")
        partial.replace(target)
        return target

    @staticmethod
    def _digest(path: Path) -> str:
        h = hashlib.sha256()
        with path.open("rb") as f:
            for chunk in iter(lambda: f.read(1 << 20), b""):
                h.update(chunk)
        return h.hexdigest()

    # --- install -------------------------------------------------------------------------

    def marker(self, tool: dict) -> Path:
        return self.markers / f"{tool['name']}@{tool['version']}"

    def install(self, with_optional: bool) -> None:
        self.root.mkdir(parents=True, exist_ok=True)
        self.markers.mkdir(exist_ok=True)
        # uv first, then python: the python kind runs the toolchain's uv.
        ordered = sorted(self.tools(with_optional), key=lambda t: (t["name"] != "uv", t["name"] != "python"))
        for tool in ordered:
            if self.marker(tool).exists():
                continue
            if tool.get("host_fallback") and shutil.which(tool["host_fallback"]):
                log(f"{tool['name']}: using {shutil.which(tool['host_fallback'])} (already on PATH)")
                continue
            log(f"{tool['name']} {tool['version']}: installing ({tool['kind']})")
            try:
                getattr(self, f"_install_{tool['kind']}")(tool)
            except SystemExit as exc:
                if not tool.get("optional"):
                    raise
                log(f"WARNING {exc} (optional: skipped, rerun to retry)")
                continue
            self.marker(tool).write_text(tool["version"] + "\n", encoding="utf-8")
        self.write_descriptor()
        (self.base / "current").write_text(self.version + "\n", encoding="utf-8")
        log(f"vnil toolchain {self.version} ready at {self.root}")

    def _install_zip(self, tool: dict) -> None:
        dest = self.root / rel(tool["dest"])
        dest.mkdir(parents=True, exist_ok=True)
        source = self.fetch(tool)
        try:
            with zipfile.ZipFile(source) as archive:
                archive.extractall(dest)
        except (OSError, zipfile.BadZipFile) as exc:
            raise SystemExit(f"{tool['name']}: extraction failed from {source} to {dest}: {exc}") from None
        if "rename" in tool:
            shutil.copyfile(dest / tool["rename"]["from"], dest / tool["rename"]["to"])

    def _install_exe(self, tool: dict) -> None:
        dest = self.root / rel(tool["dest"])
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(self.fetch(tool), dest)

    def _install_python(self, tool: dict) -> None:
        uv = shutil.which("uv", path=str(self.root / "bin")) or shutil.which("uv")
        result = subprocess.run([uv, "python", "install", tool["version"],
                                 "--install-dir", str(self.root / rel(tool["dest"])), "--no-bin"])
        if result.returncode != 0:
            raise SystemExit(f"python {tool['version']}: uv python install failed")

    def path_dirs(self, side: str) -> list[str]:
        dirs: list[str] = []
        for tool in self.tools(True, side):
            for entry in tool.get("path", []):
                d = self.root / rel(entry)
                if str(d) not in dirs and d.is_dir():
                    dirs.append(str(d))
        return dirs

    def write_descriptor(self) -> None:
        env = {k: v.replace("{{TOOLCHAIN}}", str(self.root)) for k, v in self.data["toolchain"].get("env", {}).items()}
        descriptor = {
            "version": self.version,
            "root": str(self.root),
            "sandbox_path": self.path_dirs("sandbox"),
            "host_path": self.path_dirs("host"),
            "env": env,
            "tools": sorted(m.name for m in self.markers.iterdir()),
        }
        (self.root / "toolchain.json").write_text(json.dumps(descriptor, indent=2) + "\n", encoding="utf-8")

    def descriptor(self) -> dict:
        current = self.base / "current"
        version = current.read_text(encoding="utf-8").strip() if current.exists() else self.version
        path = self.base / version / "toolchain.json"
        if not path.exists():
            raise SystemExit(f"no installed toolchain at {path.parent}: run install.ps1")
        return json.loads(path.read_text(encoding="utf-8"))


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("command", choices=["install", "verify", "paths", "root"])
    parser.add_argument("--manifest", type=Path, default=HERE / "toolchain.toml")
    parser.add_argument("--varda-home", type=Path, default=Path(os.environ.get("VARDA_HOME") or Path.home() / ".varda"))
    parser.add_argument("--optional", action="store_true", help="also the optional tools (pass-cli)")
    args = parser.parse_args()
    tc = Toolchain(args.manifest, args.varda_home.resolve())
    if args.command == "install":
        machine = {"amd64": "x86_64", "x86_64": "x86_64"}.get(platform.machine().lower(), platform.machine().lower())
        detected = f"{platform.system().lower()}-{machine}"
        if detected != tc.data["toolchain"]["platform"]:
            raise SystemExit(f"this toolchain targets {tc.data['toolchain']['platform']}, not {detected}")
        tc.install(args.optional)
    elif args.command == "verify":
        failed = []
        for tool in tc.tools():
            if "url" not in tool:
                continue
            try:
                tc.fetch(tool)
                log(f"{tool['name']} {tool['version']}: ok")
            except SystemExit as exc:
                log(f"FAIL {exc}")
                failed.append(tool["name"])
        if failed:
            raise SystemExit(f"verify failed for: {', '.join(failed)}")
    elif args.command == "paths":
        print("\n".join(tc.descriptor()["host_path"]))
    elif args.command == "root":
        print(tc.descriptor()["root"])


if __name__ == "__main__":
    main()
