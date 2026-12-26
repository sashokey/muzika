import ast
from io import BytesIO
from pathlib import Path
import re
import sys
import tokenize
import xml.etree.ElementTree as ET


def validate_boundary(path: Path, dynamic: set[int], value: ast.expr | None, annotation: ast.expr | None) -> None:
    if value is None or value.lineno not in dynamic:
        return
    if isinstance(annotation, ast.Name) and annotation.id == "object":
        return
    raise ValueError(f"{path}:{value.lineno}: validate dynamic data as object before narrowing")


def check_module(path: Path, report: Path) -> None:
    data = path.read_bytes()
    for token in tokenize.tokenize(BytesIO(data).readline):
        if token.type == tokenize.COMMENT and re.match(r"#\s*(type:\s*ignore|mypy:)", token.string):
            raise ValueError(f"{path}:{token.start[0]}: inline type-checking override")
    tree = ast.parse(data, filename=str(path))
    module = ET.parse(report).getroot()
    if module.get("name") != str(path):
        raise ValueError(f"{path}: mismatched type report")
    dynamic = {int(line.attrib["number"]) for line in module.iter("line") if line.get("precision") == "any"}
    modules = {"typing", "typing_extensions", "warnings"}
    bypasses = {"cast", "no_type_check", "no_type_check_decorator", "filterwarnings", "simplefilter", "resetwarnings"}
    for node in ast.walk(tree):
        if isinstance(node, ast.Import):
            modules.update(item.asname or item.name for item in node.names if item.name in modules)
        elif isinstance(node, ast.ImportFrom) and node.module in modules:
            if any(item.name in bypasses or item.name == "*" for item in node.names):
                raise ValueError(f"{path}:{node.lineno}: unchecked typing import")
        elif isinstance(node, ast.Attribute) and node.attr in bypasses:
            if isinstance(node.value, ast.Name) and node.value.id in modules:
                raise ValueError(f"{path}:{node.lineno}: unchecked typing directive")
        elif isinstance(node, (ast.Assign, ast.AnnAssign)):
            if isinstance(node.value, ast.Name) and node.value.id in modules:
                raise ValueError(f"{path}:{node.lineno}: rebinding a check module")
            annotation = node.annotation if isinstance(node, ast.AnnAssign) else None
            validate_boundary(path, dynamic, node.value, annotation)
        elif isinstance(node, ast.arguments):
            positional = node.posonlyargs + node.args
            offset = len(positional) - len(node.defaults)
            for arg, default in zip(positional[offset:], node.defaults, strict=True):
                validate_boundary(path, dynamic, default, arg.annotation)
            for keyword, initial in zip(node.kwonlyargs, node.kw_defaults, strict=True):
                validate_boundary(path, dynamic, initial, keyword.annotation)


def main() -> None:
    root = Path.cwd()
    reports = Path(sys.argv[1]) / "xml"
    for filename in sys.argv[2:]:
        path = Path(filename).relative_to(root)
        check_module(path, reports / f"{path}.xml")
    if len(sys.argv) < 3:
        raise ValueError("Missing Python inputs")
    (reports.parent / "checked").touch(exist_ok=False)


if __name__ == "__main__":
    main()
