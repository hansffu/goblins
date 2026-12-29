"""Validate the portable exchange with the published viewer contracts."""
import json
import runpy
import unittest
from pathlib import Path

from jsonschema import Draft7Validator

SCHEMA = Path(__file__).resolve().parents[1] / "packages/acp/schema"


class ViewerContract(unittest.TestCase):
    def test_generated_files(self):
        generate = runpy.run_path(str(SCHEMA / "generate.py"))
        for path, expected in generate["outputs"]():
            with self.subTest(path=path):
                self.assertEqual(path.read_text(), expected, "Run python3 packages/acp/schema/generate.py")

    def test_exchange(self):
        schema = json.loads((SCHEMA / "viewer.json").read_text())
        Draft7Validator.check_schema(schema)
        api = json.loads((SCHEMA / "viewer.openrpc.json").read_text())
        methods = {method["name"]: method for method in api["methods"]}
        pending = {}

        def validate(value, descriptor):
            ref = descriptor["$ref"]
            self.assertTrue(ref.startswith("viewer.json#/definitions/"))
            Draft7Validator({**schema, "$ref": ref.removeprefix("viewer.json")}).validate(value)

        for line in (SCHEMA / "example.jsonl").read_text().splitlines():
            frame = json.loads(line)
            self.assertEqual(frame["jsonrpc"], "2.0")
            if "id" not in frame:
                validate(frame["params"], api["x-notifications"][frame["method"]])
            elif "method" in frame:
                method = methods[frame["method"]]
                self.assertNotIn(frame["id"], pending)
                pending[frame["id"]] = method["result"]["schema"]
                params = method["params"]
                Draft7Validator({
                    "type": "object", "additionalProperties": False,
                    "properties": {p["name"]: p["schema"] for p in params},
                    "required": [p["name"] for p in params if p["required"]],
                }).validate(frame["params"])
            else:
                result = frame["result"]
                validate(result, pending.pop(frame["id"]))
                if "data" in result:
                    block = json.loads(result["data"])
                    validate(block, {"$ref": "viewer.json#/definitions/Block"})
                    self.assertEqual(block["revision"], result["revision"])
                    self.assertEqual(block["id"], result["id"])
        self.assertFalse(pending)
