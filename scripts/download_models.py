from __future__ import annotations

import argparse
from pathlib import Path

from huggingface_hub import snapshot_download

from readalong.model_registry import select_models


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("models", nargs="*", default=["default"])
    parser.add_argument("--out", type=Path, default=Path("hf_models"))
    args = parser.parse_args()

    args.out.mkdir(parents=True, exist_ok=True)
    for spec in select_models(args.models):
        target = args.out / spec.repo_id.replace("/", "__")
        print(f"Downloading {spec.key}: {spec.repo_id} -> {target}", flush=True)
        snapshot_download(
            repo_id=spec.repo_id,
            local_dir=target,
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
