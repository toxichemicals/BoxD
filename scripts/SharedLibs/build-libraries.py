#!/usr/bin/env python3
"""Build runtime libraries from their package source recipes and stage their files."""
from __future__ import annotations

import io
import hashlib
import os
import re
import shutil
import subprocess
import tarfile
import tempfile
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent
MANIFEST = ROOT / "sources.txt"
DIST = ROOT / "dist"
WORK = ROOT / "work"
INDEX_URLS = [
    "https://geo.mirror.pkgbuild.com/core/os/x86_64/core.files",
    "https://geo.mirror.pkgbuild.com/extra/os/x86_64/extra.files",
    "https://geo.mirror.pkgbuild.com/multilib/os/x86_64/multilib.files",
    "https://packages.xlibre.net/arch/stable/x86_64/xlibre-stable.files",
]


def field(text: str, name: str) -> str | None:
    marker = f"%{name}%"
    lines = text.splitlines()
    for i, line in enumerate(lines):
        if line == marker and i + 1 < len(lines):
            return lines[i + 1].strip()
    return None


def read_manifest() -> tuple[dict[str, str], list[str], dict[str, str]]:
    templates: dict[str, str] = {}
    paths: list[str] = []
    direct_sources: dict[str, str] = {}
    active_direct_source: str | None = None
    for raw in MANIFEST.read_text().splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        if line.startswith("Source:"):
            template = line.split("[", 1)[1].rsplit("]", 1)[0]
            if "{package}" in template:
                kind = "xlibre" if "github.com/xlibre-arch/" in template else "arch"
                templates[kind] = template
                active_direct_source = None
            else:
                active_direct_source = template
        elif line.startswith("FinishedLibsList:"):
            path = line.split("[", 1)[1].rsplit("]", 1)[0]
            paths.append(path)
            if active_direct_source:
                direct_sources[path] = active_direct_source
        else:
            raise SystemExit(f"Unrecognized manifest line: {raw}")
    if not templates or not paths:
        raise SystemExit("sources.txt needs Source and FinishedLibsList entries")
    return templates, paths, direct_sources


def normalize(path: str) -> str:
    return path.lstrip("/").removeprefix("./")


def candidates(path: str) -> list[str]:
    rel = normalize(path)
    result = [rel]
    if rel.startswith("lib/"):
        result.extend(("usr/" + rel, "usr/lib64/" + rel.removeprefix("lib/")))
    if rel.startswith("lib64/"):
        result.extend(("usr/" + rel, "usr/lib/" + rel.removeprefix("lib64/")))
    if rel.startswith("usr/lib/"):
        result.append("lib/" + rel.removeprefix("usr/lib/"))
    if rel.startswith("usr/lib64/"):
        result.append("lib64/" + rel.removeprefix("usr/lib64/"))
    if rel.startswith("usr/lib64/"):
        result.append("usr/lib/" + rel.removeprefix("usr/lib64/"))
    if rel.startswith("usr/lib/") and rel.rsplit("/", 1)[-1].startswith("ld-linux-"):
        result.append("lib64/" + rel.rsplit("/", 1)[-1])
    return list(dict.fromkeys(result))


def library_family(path: str) -> str:
    """Return a basename family so old soname paths can find current package owners."""
    name = normalize(path).rsplit("/", 1)[-1]
    if ".so." in name:
        return name.split(".so.", 1)[0] + ".so"
    # Some packages bake their version into the basename instead of using a SONAME suffix.
    match = re.match(r"^(.+?)-(?=\d)(?:\d[^/]*)\.so$", name)
    if match:
        return match.group(1) + "-*.so"
    return name


def get_bytes(url: str) -> bytes:
    request = urllib.request.Request(url, headers={"User-Agent": "BoxD-SharedLibs/1"})
    chunks: list[bytes] = []
    received = 0
    announced = 0
    with urllib.request.urlopen(request, timeout=90) as response:
        total = int(response.headers.get("Content-Length", "0") or "0")
        while True:
            chunk = response.read(1024 * 1024)
            if not chunk:
                break
            chunks.append(chunk)
            received += len(chunk)
            if received - announced >= 16 * 1024 * 1024:
                if total:
                    print(f"[shared-libs] Downloaded {received // (1024 * 1024)} / {total // (1024 * 1024)} MiB", flush=True)
                else:
                    print(f"[shared-libs] Downloaded {received // (1024 * 1024)} MiB", flush=True)
                announced = received
    print(f"[shared-libs] Download complete ({received // (1024 * 1024)} MiB)", flush=True)
    return b"".join(chunks)


def package_index(url: str, kind: str) -> dict[str, tuple[str, str]]:
    print(f"[shared-libs] Reading file index {url}", flush=True)
    index: dict[str, tuple[str, str]] = {}
    package_count = 0
    with tarfile.open(fileobj=io.BytesIO(get_bytes(url)), mode="r:*") as archive:
        members = {m.name: m for m in archive.getmembers() if m.isfile()}
        print(f"[shared-libs] Scanning {len(members)} index records", flush=True)
        for name, files_member in members.items():
            if not name.endswith("/files"):
                continue
            stem = name[:-6]
            desc_member = members.get(stem + "/desc")
            if desc_member is None:
                continue
            files_io = archive.extractfile(files_member)
            desc_io = archive.extractfile(desc_member)
            if files_io is None or desc_io is None:
                continue
            files_text = files_io.read().decode("utf-8", "replace")
            desc_text = desc_io.read().decode("utf-8", "replace")
            base = field(desc_text, "BASE")
            if not base:
                continue
            package_count += 1
            if package_count % 250 == 0:
                print(f"[shared-libs] Scanned {package_count} packages; indexed {len(index)} paths", flush=True)
            in_files = False
            for entry in files_text.splitlines():
                if entry == "%FILES%":
                    in_files = True
                elif in_files and entry.startswith("%"):
                    in_files = False
                elif in_files and entry.strip():
                    index.setdefault(normalize(entry), (kind, base))
    print(f"[shared-libs] Indexed {len(index)} paths from {package_count} packages", flush=True)
    return index


def resolve_sources(
    paths: list[str], direct_sources: dict[str, str]
) -> tuple[dict[str, list[tuple[str, str, str]]], list[str]]:
    print(f"[shared-libs] Resolving {len(paths)} listed library paths", flush=True)
    combined: dict[str, tuple[str, str]] = {}
    for url in INDEX_URLS:
        kind = "xlibre" if "xlibre.net" in url else "arch"
        combined.update({key: value for key, value in package_index(url, kind).items() if key not in combined})
    resolved: dict[str, list[tuple[str, str, str]]] = {}
    missing: list[str] = []
    for target in paths:
        found = next((combined[c] for c in candidates(target) if c in combined), None)
        if found:
            kind, base = found
            member = next(c for c in candidates(target) if c in combined)
            resolved[target] = [(kind, base, member)]
        elif target in direct_sources:
            url = direct_sources[target]
            resolved[target] = [("upstream", url, normalize(target))]
            print(f"[shared-libs] Using direct upstream source for {target}: {url}", flush=True)
        else:
            family = library_family(target)
            matches = sorted(
                (member, owner)
                for member, owner in combined.items()
                if library_family(member) == family
            )
            providers = list(dict.fromkeys((owner[0], owner[1], member) for member, owner in matches))
            if providers:
                resolved[target] = providers
                print(
                    f"[shared-libs] Matched stale path {target} by library family -> "
                    + ", ".join(f"{base}:{member}" for _, base, member in providers),
                    flush=True,
                )
            else:
                missing.append(target)
    package_total = len({(kind, base) for providers in resolved.values() for kind, base, _ in providers})
    print(
        f"[shared-libs] Matched {len(resolved)} of {len(paths)} listed paths to {package_total} source packages",
        flush=True,
    )
    if missing:
        print("[shared-libs] These listed paths have no current package owner and will be removed:", flush=True)
        for target in missing:
            print(f"  {target}", flush=True)
    return resolved, missing


def ensure_source_checkout(url: str, path: Path) -> None:
    if path.exists():
        subprocess.run(["git", "-C", str(path), "pull", "--ff-only"], check=True)
    else:
        subprocess.run(["git", "clone", "--depth", "1", url, str(path)], check=True)
    if not (path / "PKGBUILD").is_file():
        raise SystemExit(f"Source repository has no root PKGBUILD: {url}")


def build_package(base: str, url: str, checkout: Path) -> list[Path]:
    ensure_source_checkout(url, checkout)
    print(f"[shared-libs] Building {base} from source", flush=True)
    subprocess.run(["makepkg", "--syncdeps", "--noconfirm", "--cleanbuild", "--clean"], cwd=checkout, check=True)
    output = subprocess.check_output(["makepkg", "--packagelist"], cwd=checkout, text=True)
    archives = [Path(line.strip()) for line in output.splitlines() if line.strip()]
    archives = [p if p.is_absolute() else checkout / p for p in archives]
    if not archives or any(not p.is_file() for p in archives):
        raise SystemExit(f"makepkg did not produce expected package archives for {base}")
    return archives


def build_direct_upstream(url: str, checkout: Path, install_root: Path) -> Path:
    name = url.rstrip("/").rsplit("/", 1)[-1].removesuffix(".git").lower()
    build_deps = {
        "libfs": ["xorgproto", "xtrans", "xorg-util-macros"],
        "libdmx": ["xorgproto", "xtrans", "xorg-util-macros", "libx11", "libxext"],
    }.get(name)
    if build_deps is None:
        raise SystemExit(f"No direct upstream build recipe is defined for {url}")
    print(f"[shared-libs] Installing source-build dependencies for {name}", flush=True)
    subprocess.run(["sudo", "pacman", "-S", "--needed", "--noconfirm", *build_deps], check=True)
    if checkout.exists():
        subprocess.run(["git", "-C", str(checkout), "pull", "--ff-only"], check=True)
        subprocess.run(["git", "-C", str(checkout), "clean", "-ffdx"], check=True)
    else:
        subprocess.run(["git", "clone", "--depth", "1", url, str(checkout)], check=True)
    configure = checkout / "autogen.sh"
    command = "./autogen.sh" if configure.is_file() else "./configure"
    print(f"[shared-libs] Configuring direct upstream source {name}", flush=True)
    subprocess.run([command, "--prefix=/usr", "--disable-static"], cwd=checkout, check=True)
    subprocess.run(["make", f"-j{min(os.cpu_count() or 2, 4)}"], cwd=checkout, check=True)
    shutil.rmtree(install_root, ignore_errors=True)
    install_root.mkdir(parents=True)
    subprocess.run(["make", f"DESTDIR={install_root}", "install"], cwd=checkout, check=True)
    return install_root


def archive_members(archive: Path) -> set[str]:
    output = subprocess.check_output(["tar", "--zstd", "-tf", str(archive)], text=True)
    return {normalize(line) for line in output.splitlines() if normalize(line) not in ("", ".")}


def is_shared_object(path: str) -> bool:
    name = path.rsplit("/", 1)[-1]
    return name.endswith(".so") or bool(re.search(r"\.so\.\d[0-9A-Za-z.+_-]*$", name))


def safe_member(path: str) -> bool:
    return bool(path) and not path.startswith("/") and all(part not in ("", ".", "..") for part in path.split("/"))


def main() -> None:
    mode = "--inside-chroot" if "--inside-chroot" in os.sys.argv else "--remote-arch" if "--remote-arch" in os.sys.argv else None
    if mode is None:
        raise SystemExit("Use ./build-in-chroot.sh or tapepack --deploy with --remote-arch")
    if os.geteuid() == 0:
        raise SystemExit("Source builds must run as the unprivileged builder user inside the bootstrap environment")
    if shutil.which("makepkg") is None:
        raise SystemExit("The temporary source build environment is missing makepkg")
    templates, paths, direct_sources = read_manifest()
    resolved, missing = resolve_sources(paths, direct_sources)
    groups: dict[tuple[str, str], list[str]] = {}
    target_groups: dict[str, set[tuple[str, str]]] = {}
    for target, providers in resolved.items():
        for kind, base, _ in providers:
            group = (kind, base)
            groups.setdefault(group, []).append(target)
            target_groups.setdefault(target, set()).add(group)

    DIST.mkdir(parents=True, exist_ok=True)
    WORK.mkdir(parents=True, exist_ok=True)
    stage = Path(tempfile.mkdtemp(prefix="boxd-source-libs-"))
    ledger: list[str] = ["# Built from source package recipes; source URLs and installed paths follow."]
    copied_targets: set[str] = set()
    try:
        for (kind, base), targets in sorted(groups.items()):
            source_url = base if kind == "upstream" else templates[kind].format(package=base)
            checkout_id = hashlib.sha256(base.encode()).hexdigest()[:12]
            checkout_name = f"upstream-{checkout_id}" if kind == "upstream" else f"{kind}-{base}"
            checkout = WORK / checkout_name
            selected_members: set[str] = set()
            extracted = stage / ".pkg-extract"
            if kind == "upstream":
                install_root = stage / f".upstream-install-{checkout_id}"
                output_root = build_direct_upstream(source_url, checkout, install_root)
                source_commit = subprocess.check_output(["git", "-C", str(checkout), "rev-parse", "HEAD"], text=True).strip()
                for source in output_root.rglob("*"):
                    if not (source.is_file() or source.is_symlink()):
                        continue
                    member = source.relative_to(output_root).as_posix()
                    if not is_shared_object(member) or not safe_member(member):
                        continue
                    destination = stage / member
                    destination.parent.mkdir(parents=True, exist_ok=True)
                    destination.unlink(missing_ok=True)
                    if source.is_symlink():
                        destination.symlink_to(os.readlink(source))
                    else:
                        shutil.copy2(source, destination)
                    selected_members.add(member)
                shutil.rmtree(output_root, ignore_errors=True)
            else:
                archives = build_package(base, source_url, checkout)
                source_commit = subprocess.check_output(["git", "-C", str(checkout), "rev-parse", "HEAD"], text=True).strip()
                for archive in archives:
                    members = archive_members(archive)
                    selected = sorted(member for member in members if is_shared_object(member) and safe_member(member))
                    if not selected:
                        continue
                    print(f"[shared-libs] Extracting {len(selected)} shared objects from {archive.name}", flush=True)
                    extracted.mkdir(exist_ok=True)
                    subprocess.run(["tar", "--zstd", "-xpf", str(archive), "-C", str(extracted), "--", *selected], check=True)
                    for member in selected:
                        source = extracted / member
                        destination = stage / member
                        destination.parent.mkdir(parents=True, exist_ok=True)
                        destination.unlink(missing_ok=True)
                        if source.is_symlink():
                            destination.symlink_to(os.readlink(source))
                        elif source.is_file():
                            shutil.copy2(source, destination)
                        selected_members.add(member)
                    shutil.rmtree(extracted)
            if not selected_members:
                raise SystemExit(f"Source build {base} produced no shared objects")
            for target in sorted(set(targets)):
                if len(target_groups[target]) != 1:
                    print(
                        f"[shared-libs] Skipping compatibility alias for {target}: "
                        "multiple packages provide this library family",
                        flush=True,
                    )
                    continue
                target_name = normalize(target).rsplit("/", 1)[-1]
                if target_name in (member.rsplit("/", 1)[-1] for member in selected_members):
                    # Keep compatibility layouts such as /lib and /lib64 only when the
                    # source output has the exact same filename. Never relabel a newer
                    # SONAME as an older ABI.
                    source_member = next(
                        member
                        for member in sorted(selected_members)
                        if member.rsplit("/", 1)[-1] == target_name
                    )
                    destination_rel = normalize(target)
                    canonical_rel = source_member
                    if destination_rel != canonical_rel:
                        destination = stage / destination_rel
                        destination.parent.mkdir(parents=True, exist_ok=True)
                        destination.unlink(missing_ok=True)
                        link = os.path.relpath(stage / canonical_rel, destination.parent)
                        destination.symlink_to(link)
                    copied_targets.add(target)
                    ledger.append(f"Source: [{source_url}]")
                    ledger.append(f"# Source commit: {source_commit}")
                    ledger.append(f"FinishedLibsList:[{target}]")
            shutil.rmtree(extracted)

        # Every old listed path is removed before the new package payload is installed.
        # Current package outputs are staged above; unowned obsolete paths stay removed.
        remove_list = DIST / "remove-old-paths.txt"
        remove_list.write_text("\n".join(paths) + "\n")
        unaccounted = sorted(set(paths) - copied_targets - set(missing))
        if unaccounted:
            print("[shared-libs] No exact-name replacement was emitted for these paths; package outputs may use a new SONAME:", flush=True)
            for target in unaccounted:
                print(f"  {target}", flush=True)

        inner = DIST / "rootfs-libs.tar.zst"
        inner.unlink(missing_ok=True)
        subprocess.run(["tar", "--zstd", "-cpf", str(inner), "-C", str(stage), "."], check=True)
        (DIST / "sources-resolved.txt").write_text("\n".join(ledger) + "\n")
    finally:
        shutil.rmtree(stage, ignore_errors=True)
    print(
        f"[shared-libs] Built shared-object outputs from {len(groups)} source packages; "
        f"replaced {len(copied_targets)} listed paths and marked {len(missing)} obsolete paths for removal",
        flush=True,
    )


if __name__ == "__main__":
    main()
