"""Read and freeze v2 bundle pages without changing the event ledger."""

import hashlib
import os
import re
from pathlib import Path


class PageError(ValueError):
    pass


def page_fields(data):
    fields = {}
    for line in data.decode("utf-8").splitlines():
        if line.startswith("## "):
            break
        match = re.fullmatch(r"(goal|kind|predicate|expect|baseline|rounds|delivery):\s*(.*?)\s*", line)
        if match:
            key, value = match.groups()
            if key in fields:
                raise PageError(f"bundle page repeats {key}")
            fields[key] = value
    for key in ("goal", "predicate", "expect", "baseline", "rounds"):
        if not fields.get(key):
            raise PageError(f"bundle page needs {key}:")
    if fields["expect"] == fields["baseline"]:
        raise PageError("bundle baseline must differ from expect")
    count = fields["rounds"]
    if not re.fullmatch(r"[1-9][0-9]*", count):
        raise PageError("bundle rounds must be a positive integer")
    fields["rounds"] = int(count)
    if fields.get("delivery", "each-round") not in ("on-met", "each-round"):
        raise PageError("bundle delivery must be on-met or each-round")
    fields.setdefault("kind", "outcome")
    if fields["kind"] == "batch" and (int(count) != 1 or not re.fullmatch(r"same=[0-9]+ of [0-9]+", fields["expect"])):
        raise PageError("a batch needs one round and an expectation of the form 'same=N of M'")
    return fields


def frozen_page(page):
    page = Path(page)
    data = page.read_bytes()
    fields = page_fields(data)
    digest, frozen = freeze_bytes(page, data)
    return {**fields, "sha256": digest, "file": str(frozen)}


def freeze_bytes(page, data):
    page = Path(page)
    digest = hashlib.sha256(data).hexdigest()
    frozen = page.with_name(f"{page.stem}.{digest[:8]}{page.suffix}")
    try:
        with frozen.open("xb") as stream:
            stream.write(data)
            os.fchmod(stream.fileno(), 0o444)
    except FileExistsError:
        if frozen.read_bytes() != data:
            raise PageError(f"the frozen page {frozen} has different content")
    return digest, frozen
