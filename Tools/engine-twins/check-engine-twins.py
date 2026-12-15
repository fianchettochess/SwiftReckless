#!/usr/bin/env python3
"""Fail CI when the engine twins drift (Fianchetto-ln54a).

SwiftStockfish and SwiftReckless stay dependency-free of each other, so each
carries its own copy of the engine-neutral NNUE code: the SHA-256 kernel, the
net check and memo, the download provisioner, and their tests. These files are
TWINS: after name normalisation (Stockfish/Reckless -> {Engine}, the other
engine -> {Sibling}, sf_/rk_ -> {p}_ ...) they must be byte-identical. What
really differs between the engines (net names, digests, sizes, URLs, public
errors) is data in the non-twin files StockfishNetworkLoader*.swift /
RecklessNetworkLoader*.swift, never in a twin.

WHY A COMMITTED SNAPSHOT. Tools/engine-twins/ holds the normalised twins, and
is byte-identical in both repositories. Each repository's CI compares its own
twins with it. That is hermetic (no network, no token, no sibling checkout, so
it runs the same on a fork, in Docker and offline) and has no pin to bump in a
circle, which fetching the sibling at a pinned commit would need: each repo
would have to pin a commit of the other that already contains the change. The
cost is that a snapshot updated in one repository only is not seen by the
other's CI; `--sibling` closes that wherever both checkouts exist, and the
release workflow (.github/workflows/release.yml) runs it: its `Check engine twins against the sibling repository`
step checks out the sibling's default branch and compares both repositories'
twins and snapshots directly, failing the release on drift.

Also checks that the engine module (Sources/Swift<Engine>) never imports
networking: downloading is the opt-in Swift<Engine>NetworkDownload product.

Usage (from either repository):
    python3 Tools/check-engine-twins.py                    # CI
    python3 Tools/check-engine-twins.py --update           # after editing a twin
    python3 Tools/check-engine-twins.py --sibling ../SwiftReckless

To change a twin: edit it here, run --update, copy Tools/engine-twins/ into the
sibling repository, port the edit there, and run this script there (or once
here with --sibling). This script is itself a twin, kept byte-identical.
"""

import argparse
import difflib
import pathlib
import re
import sys

# The two engines and their C-symbol prefixes.
ENGINES = {"Stockfish": "sf", "Reckless": "rk"}

# (path, with {E} for the engine name; snapshot file name; normalise?)
TWINS = [
    ("Sources/C{E}NetworkHash/SHA256.c", "SHA256.c", True),
    ("Sources/C{E}NetworkHash/include/C{E}NetworkHash.h", "CNetworkHash.h", True),
    ("Sources/Swift{E}/SHA256.swift", "SHA256.swift", True),
    ("Sources/Swift{E}/{E}NetworkVerification.swift", "NetworkVerification.swift", True),
    ("Sources/Swift{E}NetworkDownload/{E}NetworkDownload.swift", "NetworkDownload.swift", True),
    ("Tests/Swift{E}Tests/SHA256Tests.swift", "SHA256Tests.swift", True),
    ("Tests/Swift{E}Tests/NetworkHashBinaryTests.swift", "NetworkHashBinaryTests.swift", True),
    ("Tests/Swift{E}Tests/TestSHA256.swift", "TestSHA256.swift", True),
    ("Tests/Swift{E}Tests/TransportSpy.swift", "TransportSpy.swift", True),
    ("Tests/Swift{E}Tests/{E}NetworkVerificationTests.swift", "NetworkVerificationTests.swift", True),
    ("Tests/Swift{E}Tests/{E}NetworkDownloadTests.swift", "NetworkDownloadTests.swift", True),
    # The check itself, verbatim: it names both engines, so it is not normalised.
    ("Tools/check-engine-twins.py", "check-engine-twins.py", False),
]

SNAPSHOT_DIR = "Tools/engine-twins"
NETWORK_FREE_DIR = "Sources/Swift{E}"
NETWORK_WORDS = ("FoundationNetworking", "URLSession")


def engine_of(root):
    found = [name for name in ENGINES if (root / f"Sources/Swift{name}").is_dir()]
    if len(found) != 1:
        sys.exit(f"{root}: expected exactly one of Sources/Swift{{{','.join(ENGINES)}}}")
    return found[0]


def normalise(text, engine):
    sibling = next(name for name in ENGINES if name != engine)
    for name, token in ((engine, "Engine"), (sibling, "Sibling")):
        text = text.replace(name.upper(), "{" + token.upper() + "}")
        text = text.replace(name, "{" + token + "}")
        text = text.replace(name.lower(), "{" + token.lower() + "}")
    for name, token in ((engine, "p"), (sibling, "q")):
        text = re.sub(r"(?<![A-Za-z0-9_])" + ENGINES[name] + "_", "{" + token + "}_", text)
    return text


def twin_texts(root):
    engine = engine_of(root)
    texts = {}
    for template, snapshot, normalised in TWINS:
        path = root / template.replace("{E}", engine)
        if not path.is_file():
            texts[snapshot] = (path, None)
            continue
        text = path.read_text(encoding="utf-8")
        texts[snapshot] = (path, normalise(text, engine) if normalised else text)
    return engine, texts


def diff(expected, actual, expected_name, actual_name):
    return "".join(difflib.unified_diff(
        expected.splitlines(keepends=True), actual.splitlines(keepends=True),
        expected_name, actual_name, n=2,
    ))


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--update", action="store_true",
                        help="rewrite Tools/engine-twins/ from this repository's twins")
    parser.add_argument("--sibling", type=pathlib.Path,
                        help="the other engine repository, to compare against directly")
    args = parser.parse_args()

    root = pathlib.Path(__file__).resolve().parent.parent
    engine, texts = twin_texts(root)
    snapshot_dir = root / SNAPSHOT_DIR
    problems = []

    missing = [str(path.relative_to(root)) for path, text in texts.values() if text is None]
    if missing:
        sys.exit("missing twin files:\n  " + "\n  ".join(missing))

    if args.update:
        snapshot_dir.mkdir(parents=True, exist_ok=True)
        for stale in snapshot_dir.iterdir():
            if stale.name not in texts:
                stale.unlink()
        for snapshot, (_, text) in texts.items():
            (snapshot_dir / snapshot).write_text(text, encoding="utf-8")
        print(f"updated {SNAPSHOT_DIR}/ from {engine}; copy it into the sibling repository and port the change")
        return 0

    # 1. Every twin matches the committed snapshot.
    present = {path.name for path in snapshot_dir.iterdir()} if snapshot_dir.is_dir() else set()
    for extra in sorted(present - set(texts)):
        problems.append(f"{SNAPSHOT_DIR}/{extra} is not a listed twin")
    for snapshot, (path, text) in texts.items():
        if snapshot not in present:
            problems.append(f"{SNAPSHOT_DIR}/{snapshot} is missing")
            continue
        expected = (snapshot_dir / snapshot).read_text(encoding="utf-8")
        if text != expected:
            problems.append(
                f"{path.relative_to(root)} drifted from its twin snapshot:\n"
                + diff(expected, text, f"{SNAPSHOT_DIR}/{snapshot}", str(path.relative_to(root)))
            )

    # 2. The engine module never touches the network.
    core = root / NETWORK_FREE_DIR.replace("{E}", engine)
    for source in sorted(core.rglob("*.swift")):
        for number, line in enumerate(source.read_text(encoding="utf-8").splitlines(), 1):
            for word in NETWORK_WORDS:
                if word in line:
                    problems.append(
                        f"{source.relative_to(root)}:{number}: '{word}' in the engine module; "
                        f"networking belongs in Swift{engine}NetworkDownload"
                    )

    # 3. Optionally, the sibling repository directly.
    if args.sibling:
        sibling_root = args.sibling.resolve()
        sibling_engine, sibling_texts = twin_texts(sibling_root)
        if sibling_engine == engine:
            sys.exit(f"--sibling {sibling_root} is another {engine} checkout")
        for snapshot, (path, text) in texts.items():
            sibling_path, sibling_text = sibling_texts[snapshot]
            if sibling_text is None:
                problems.append(f"{sibling_path} is missing")
            elif sibling_text != text:
                problems.append(
                    f"{path.relative_to(root)} and {sibling_path} differ after normalisation:\n"
                    + diff(text, sibling_text, str(path.relative_to(root)), str(sibling_path))
                )
            sibling_snapshot = sibling_root / SNAPSHOT_DIR / snapshot
            if snapshot_dir.joinpath(snapshot).is_file() and (
                not sibling_snapshot.is_file()
                or sibling_snapshot.read_bytes() != snapshot_dir.joinpath(snapshot).read_bytes()
            ):
                problems.append(f"{sibling_snapshot} differs from {SNAPSHOT_DIR}/{snapshot}")

    if problems:
        print("\n\n".join(problems))
        print(f"\nengine twins: {len(problems)} problem(s). Change both engine packages together; "
              "see the header of Tools/check-engine-twins.py.")
        return 1
    print(f"engine twins: {len(texts)} {engine} twins match {SNAPSHOT_DIR}/"
          + (f" and {args.sibling}" if args.sibling else ""))
    return 0


if __name__ == "__main__":
    sys.exit(main())
