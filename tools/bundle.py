"""Package the local WebAssembly example as one offline HTML file."""
from base64 import b64encode
from pathlib import Path
import sys


def bundle(template, wasm, output, *assets):
    document = Path(template).read_text(encoding="utf-8")
    entries = {"valley.wasm": b64encode(Path(wasm).read_bytes()).decode("ascii")}
    for asset in map(Path, assets):
        entries[asset.name] = asset.read_text(encoding="utf-8")
    for name, contents in entries.items():
        token = "{{" + name + "}}"
        if document.count(token) != 1:
            raise ValueError(f"Expected one {name} placeholder in the template")
        document = document.replace(token, contents)
    Path(output).write_text(document, encoding="utf-8")


if __name__ == "__main__":
    bundle(*sys.argv[1:])
