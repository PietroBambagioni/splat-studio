"""Copies an executable and every non-system library it loads into one folder that depends on nothing else.

    /usr/bin/python3 -I bundle.py <executable> <folder> <list>

Makes <folder>/bin/<executable>, <folder>/lib/*.dylib and <folder>/licenses/. References between the files
become relative, and each file is signed again, ad hoc, since changing it breaks its signature. <list> gets
the package, version and SHA-256 of every file; packages whose version differs from the list that was there
are printed.
"""

import hashlib
import shutil
import subprocess
import sys
from pathlib import Path


def run(*command: "str | Path") -> str:
    return subprocess.run([str(c) for c in command], check=True, capture_output=True, text=True).stdout


def rpaths(binary: Path) -> "list[str]":
    lines = run("otool", "-l", binary).splitlines()
    return [lines[i + 2].split()[1] for i, line in enumerate(lines) if line.strip() == "cmd LC_RPATH"]


def references(binary: Path) -> "dict[str, Path]":
    """The libraries `binary` loads that are not the system's: the name it uses, and the file."""
    own_id = run("otool", "-D", binary).splitlines()[1:]
    found: "dict[str, Path]" = {}
    for line in run("otool", "-L", binary).splitlines()[1:]:
        name = line.split(" (compatibility")[0].strip()
        if name in own_id or name.startswith(("/usr/lib/", "/System/")):
            continue
        folders = [str(binary.parent)] if name.startswith("@") else [""]
        if name.startswith("@rpath/"):
            folders = [r.replace("@loader_path", str(binary.parent)) for r in rpaths(binary)] + folders
        tail = name.split("/", 1)[1] if name.startswith("@") else name
        candidates = [Path(folder) / tail if folder else Path(tail) for folder in folders]
        match = next((c for c in candidates if c.exists()), None)
        if match is None:
            raise SystemExit(f"{binary}: cannot find {name}")
        found[name] = match.resolve()
    return found


def package(binary: Path) -> "tuple[str, str]":
    """The Homebrew package and version a file comes from; our own build has neither."""
    if "Cellar" not in binary.parts:
        return "-", "-"
    start = binary.parts.index("Cellar")
    return binary.parts[start + 1], binary.parts[start + 2]


def versions(listing: Path) -> "dict[str, str]":
    if not listing.exists():
        return {}
    rows = [line.split() for line in listing.read_text().splitlines() if line and not line.startswith("#")]
    return {row[1]: row[2] for row in rows}


def main() -> None:
    executable, output, listing = Path(sys.argv[1]).resolve(), Path(sys.argv[2]), Path(sys.argv[3])
    files: "dict[Path, dict[str, Path]]" = {}
    queue = [executable]
    while queue:
        binary = queue.pop()
        if binary not in files:
            files[binary] = references(binary)
            queue += files[binary].values()
    # The name a library is loaded by, such as libceres.4.dylib, not that of the file behind the symlink.
    names: "dict[Path, str]" = {}
    for loaded in files.values():
        for name, path in loaded.items():
            names.setdefault(path, Path(name).name)
    if len(set(names.values())) != len(names):
        raise SystemExit("two different libraries have the same name")

    if output.exists():
        shutil.rmtree(output)
    for folder in ("bin", "lib", "licenses"):
        (output / folder).mkdir(parents=True)
    for binary, loaded in files.items():
        is_executable = binary == executable
        target = output / ("bin/" + binary.name if is_executable else "lib/" + names[binary])
        shutil.copyfile(binary, target)
        target.chmod(0o755)
        changes = [x for name, path in loaded.items()
                   for x in ("-change", name, ("@loader_path/../lib/" if is_executable else "@loader_path/") + names[path])]
        changes += [x for path in rpaths(binary) for x in ("-delete_rpath", path)]
        if not is_executable:
            changes += ["-id", "@loader_path/" + names[binary]]
        run("install_name_tool", *changes, target)
        run("codesign", "--force", "--sign", "-", target)
        if "Cellar" in binary.parts:
            keg = Path(*binary.parts[: binary.parts.index("Cellar") + 3])
            for text in sorted(keg.glob("*")):
                if text.is_file() and text.name.upper().startswith(("LICENSE", "LICENCE", "COPYING", "COPYRIGHT")):
                    shutil.copyfile(text, output / "licenses" / f"{keg.parent.name}-{keg.name}-{text.name}")
    before = versions(listing)
    rows = []
    for binary in files:
        file = "bin/" + binary.name if binary == executable else "lib/" + names[binary]
        rows.append((file, *package(binary), hashlib.sha256((output / file).read_bytes()).hexdigest()))
    header = "# What the app's COLMAP is made of: file, Homebrew package, version, SHA-256. Written by build.sh.\n"
    listing.write_text(header + "".join(f"{f:38} {p:16} {v:12} {h}\n" for f, p, v, h in sorted(rows)))
    after = versions(listing)
    for name in sorted(before.keys() | after.keys()):
        if before and before.get(name) != after.get(name):
            print(f"CHANGED {name}: {before.get(name, 'absent')} before, {after.get(name, 'absent')} now")
    size = sum(f.stat().st_size for f in output.rglob("*") if f.is_file())
    print(f"{output}: {len(names)} libraries, {size / 1e6:.0f} MB")


if __name__ == "__main__":
    main()
