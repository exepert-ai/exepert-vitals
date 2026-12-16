"""Validate exepert-vitals JSON files against the schemas in docs/.

    python scripts/validate-report.py report.json [snapshot.json ...]

Needs `pip install jsonschema`. The schema is picked from each file's
"schema" field. Exits non-zero if any file does not validate.
"""
import json
import pathlib
import sys

import jsonschema

DOCS = pathlib.Path(__file__).resolve().parent.parent / "docs"
SCHEMAS = {
    "exepert-vitals/report/1": DOCS / "report.schema.json",
    "exepert-vitals/snapshot/1": DOCS / "snapshot.schema.json",
}


def main() -> int:
    bad = 0
    for name in sys.argv[1:]:
        data = json.loads(pathlib.Path(name).read_text(encoding="utf-8"))
        schema_path = SCHEMAS.get(data.get("schema"))
        if schema_path is None:
            print(f"{name}: unknown schema {data.get('schema')!r}")
            bad += 1
            continue
        schema = json.loads(schema_path.read_text(encoding="utf-8"))
        errors = sorted(jsonschema.Draft202012Validator(schema).iter_errors(data), key=lambda e: list(e.path))
        if errors:
            bad += 1
            for e in errors[:20]:
                print(f"{name}: {'/'.join(map(str, e.path))}: {e.message}")
        else:
            print(f"{name}: valid {data['schema']}")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
