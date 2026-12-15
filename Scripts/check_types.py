import ast
from pathlib import Path
import sys
import xml.etree.ElementTree as ET


def validate_boundary(path: Path, dynamic: set[int], value: ast.expr | None, annotation: ast.expr | None) -> None:
    if value is None or value.lineno not in dynamic:
        return
    if isinstance(annotation, ast.Name) and annotation.id == "object":
        return
    raise ValueError(f"{path}:{value.lineno}: validate dynamic data as object before narrowing")


def check_module(path: Path, report: Path) -> None:
    tree = ast.parse(path.read_bytes(), filename=str(path))
    module = ET.parse(report).getroot()
    if module.get("name") != str(path):
        raise ValueError(f"{path}: mismatched type report")
    dynamic = {int(line.attrib["number"]) for line in module.iter("line") if line.get("precision") == "any"}
    typing_modules = {"typing", "typing_extensions"}
    bypasses = {"cast", "no_type_check", "no_type_check_decorator"}
    for node in ast.walk(tree):
        if isinstance(node, ast.Import):
            typing_modules.update(item.asname or item.name for item in node.names if item.name in typing_modules)
        elif isinstance(node, ast.ImportFrom) and node.module in typing_modules:
            if any(item.name in bypasses or item.name == "*" for item in node.names):
                raise ValueError(f"{path}:{node.lineno}: unchecked typing import")
        elif isinstance(node, ast.Attribute) and node.attr in bypasses:
            if isinstance(node.value, ast.Name) and node.value.id in typing_modules:
                raise ValueError(f"{path}:{node.lineno}: unchecked typing directive")
        elif isinstance(node, ast.Assign):
            validate_boundary(path, dynamic, node.value, None)
        elif isinstance(node, ast.AnnAssign):
            validate_boundary(path, dynamic, node.value, node.annotation)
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


if __name__ == "__main__":
    main()
