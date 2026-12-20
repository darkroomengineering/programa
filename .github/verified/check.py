"""Compare the four checked-out reorder helpers in isolation. No dispatch or persistence."""
import hashlib
from itertools import product
import json
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
COUNT = 21929
# Ordered input and expected output pairs from the verified v1 replay.
SHA256 = "1862cf735f33d85b8e5e7bb7ec2a91d9040533e3e05074a8750219c55dd0b69c"


def tab_order():
    for count in range(17):
        order = [str(index) for index in range(count)]
        for pinned_prefix in range(count + 1):
            pinned = set(order[:pinned_prefix])
            for source, before in product(order, [*order, None]):
                requested = order.copy()
                if before != source:
                    requested.remove(source)
                    insertion = len(requested) if before is None else requested.index(before)
                    requested.insert(insertion, source)
                expected = sorted(requested, key=lambda tab: tab not in pinned)
                yield (
                    dict(order=order, pinned_prefix=pinned_prefix, source=source, before=before),
                    dict(order=expected, changed=expected != order, error=None),
                )
            invalid_moves = [("missing", None)]
            if order:
                invalid_moves.append((order[0], "missing"))
            for source, before in invalid_moves:
                yield (
                    dict(order=order, pinned_prefix=pinned_prefix, source=source, before=before),
                    dict(order=order, changed=None, error="not_found"),
                )


def encode(data):
    return "\t".join((",".join(data["order"]), str(data["pinned_prefix"]), data["source"], data["before"] or "-"))


def decode(line):
    fields = line.split("\t")
    order, changed, error = fields
    return dict(
        order=order.split(",") if order else [],
        changed={"true": True, "false": False, "-": None}[changed],
        error=None if error == "-" else error,
    )


def item(source, marker):
    start = source.index(f"\n{marker}") + 1
    return source[start : source.index("\n}", start) + 2]


def build(binary):
    source = (ROOT / "core/crates/programa-domain/src/lib.rs").read_text(encoding="utf-8")
    functions = "\n\n".join(item(source, "fn " + name + "(") for name in (
        "surface_index", "reorder_surface", "clamped_insert_index", "not_found"
    ))
    harness = (HERE / "tabs.rs.in").read_text(encoding="utf-8")
    code = harness.replace("@ORDER_FUNCTIONS@", functions)
    subprocess.run(["rustc", "--edition=2024", "-o", binary, "-"], input=code, text=True, check=True)


def main():
    rows = list(tab_order())
    digest = hashlib.sha256()
    for pair in rows:
        digest.update((json.dumps(pair, sort_keys=True, separators=(",", ":")) + "\n").encode())
    if len(rows) != COUNT or digest.hexdigest() != SHA256:
        raise SystemExit("Fixture drift. Review the inputs and the proof before updating the baseline.")
    with TemporaryDirectory() as directory:
        binary = Path(directory) / "replay"
        build(binary)
        inputs = "".join(encode(data) + "\n" for data, _ in rows)
        lines = subprocess.check_output([binary], input=inputs, text=True).splitlines()
    if len(lines) != COUNT:
        raise SystemExit(f"Expected {COUNT} results, received {len(lines)}")
    for index, ((data, expected), line) in enumerate(zip(rows, lines), 1):
        actual = decode(line)
        if actual != expected:
            raise SystemExit(f"programa-tab-order:{index} {data!r} expected {expected!r}, received {actual!r}")
    print(f"programa-tab-order matched {COUNT} cases")


if __name__ == "__main__":
    main()
