"""Emit an Icarus-only file list; do not modify or vendor submodule sources."""

import argparse
import os
from pathlib import Path


def main():
    here = Path(__file__).resolve().parent
    root = here.parents[1]
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("outdir", nargs="?", type=Path, default=here / ".work" / "iverilog")
    out = parser.parse_args().outdir.resolve()
    if out == here or out == here / "smstang" or here / "smstang" in out.parents:
        parser.error("choose a build directory outside the synthesis sources")
    out.mkdir(parents=True, exist_ok=True)

    files = (here / "sources.f").read_text().splitlines()
    sprites = "rtl/sega8/smstang/src/vdp_sprites.v"
    text = (root / sprites).read_text(encoding="utf-8")
    # Icarus can elaborate this unpacked-array assignment pattern, but its VVP
    # backend aborts when emitting it. Each element is just one enable bit.
    old = "enable <= '{(MAX_SPPL+1){1'b0}};"
    if text.count(old) != 1:
        raise SystemExit("Unexpected vdp_sprites.v: check the smstang submodule pin")
    generated = out / "vdp_sprites.v"
    generated.write_text(text.replace(old, "for (integer j=0; j<=MAX_SPPL; j=j+1) enable[j] <= 1'b0;"),
                         encoding="utf-8")
    try:
        path = Path(os.path.relpath(generated, root))
    except ValueError:  # output and checkout can be on different Windows drives
        path = generated
    files[files.index(sprites)] = path.as_posix()
    manifest = out / "sources.f"
    manifest.write_text("\n".join(files) + "\n", encoding="utf-8")
    print(manifest)


if __name__ == "__main__":
    main()
