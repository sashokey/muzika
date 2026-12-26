import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
from typing import override
import unittest
import warnings


ROOT = Path(__file__).resolve().parents[2]
CHECK = Path(sys.argv.pop(1)).resolve()
PROJECT = "muzika.xcodeproj/project.pbxproj"
SPECTRUM = "Modules/Playback/FrequencySpectrum.swift"
SOURCE_ROOTS = ("App", "UI", "Modules")
RUNNERS = ("Architecture", "Lyrics", "Performance", "Playback")


class PolicyFixture(unittest.TestCase):
    @override
    def setUp(self) -> None:
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name).resolve()
        for directory in ("Tests", "Scripts", *SOURCE_ROOTS, "Resources", "muzika.xcodeproj"):
            shutil.copytree(ROOT / directory, self.root / directory)
        shutil.copy(ROOT / "Version.xcconfig", self.root)

    def sources(self) -> list[Path]:
        return [p for name in SOURCE_ROOTS for p in (self.root / name).rglob("*.swift")]

    def verify(self, rejected: str | None = None, **settings: str) -> None:
        result = subprocess.run([CHECK, self.root], capture_output=True, text=True,
                                env={**os.environ, **settings})
        if rejected is None:
            self.assertEqual(result.returncode, 0, result.stderr)
        else:
            self.assertNotEqual(result.returncode, 0, rejected)
            self.assertIn(rejected, result.stderr)

    def replace(self, path: str, old: str, new: str) -> None:
        original = (ROOT / path).read_text()
        self.assertIn(old, original)
        (self.root / path).write_text(original.replace(old, new, 1))


class SwiftPolicyTests(PolicyFixture):
    def test_swift_commands(self) -> None:
        trace = self.root / "compiler inputs"
        hooks = self.root / "mock compiler"
        hooks.write_text(r"""xcrun() {
    if [[ "$1" == --find && "$2" == swift ]]; then
        printf '%s\n' /tools/bin/swift
        return
    fi
    if [[ "$1" != swiftc ]]; then return 77; fi
    shift
    printf '%s\0' "$@" >> "$TRACE"
    printf '\0' >> "$TRACE"
    local previous=""
    for argument in "$@"; do
        if [[ "$previous" == -o && "$argument" == */SwiftPolicy ]]; then
            cp /usr/bin/true "$argument"
            return
        fi
        if [[ "$argument" == -dump-ast ]]; then
            printf '%s\n' '(source_file "sample.swift"'
            return
        fi
        previous="$argument"
    done
    return 79
}
""")
        (self.root / "Scripts/check-tools.sh").write_text('mkdir "$1/report"\n: > "$1/report/checked"\n')
        verifier = self.root / "Scripts/check_membership.py"
        roles = self.root / "checked roles"
        verifier.write_text('import sys\nfrom pathlib import Path\n'
                            'with (Path(__file__).parents[1] / "checked roles").open("a") as stream:\n'
                            '    print(sys.argv[1], file=stream)\nprint(sys.argv[1])\n')
        env = {**os.environ, "BASH_ENV": str(hooks), "TRACE": str(trace),
               "TMPDIR": str(self.root), "TEMP_DIR": str(self.root)}
        strict = ("-swift-version 6 -warnings-as-errors -strict-concurrency=complete -strict-memory-safety "
                  "-require-explicit-sendable -warn-implicit-overrides -enforce-exclusivity=checked "
                  "-enable-upcoming-feature ExistentialAny").split()
        policy = [self.root / "Scripts/SwiftPolicy.swift", self.root / "Tests/Performance/PerformanceScenario.swift"]
        main = self.root / "App/MuzikaApp.swift"
        app = sorted((p for p in self.sources() if p != main), key=os.fsencode)
        suites = {name: sorted((self.root / "Tests" / name).glob("*.swift")) + app for name in RUNNERS}
        lyrics = sorted((self.root / "Tests/Lyrics").glob("*.swift"))
        for folder, files in (
            ("Lyrics", "LyricsParser LyricsTTMLParser LyricsLoader"),
            ("Library", "AudioTrack AudioCodec AudioFileMetadata FLACMetadata LibraryFileAccess LibraryScanner TrackIdentity"),
            ("Lyrics", "LyricsDocument LyricsGeometry LyricsCountdownLayer LyricsRendering TimedLyricsScrollView "
                       "LyricsPanel UntimedLyricsScrollDriver"),
        ):
            lyrics.extend(self.root / "Modules" / folder / f"{stem}.swift" for stem in files.split())

        host = "/tools/bin/../lib/swift/host"
        outputs = {"Architecture": "ArchitectureCheck", "Lyrics": "InstrumentalTransitionCheck",
                   "Performance": "MuzikaPerformance", "Playback": "ConfirmedPlaybackCheck.app/Contents/MacOS/ConfirmedPlaybackCheck"}
        for suite in RUNNERS:
            env[f"MUZIKA_{suite.upper()}_MODULE_CACHE"] = str(self.root / suite)

        def normalize(argument: str) -> str:
            relative = argument.removeprefix(str(self.root) + "/")
            return re.sub(r"^muzika-([a-z]+)\.[a-zA-Z0-9]{8}/", r"scratch/\1/", relative)

        def verify(runner: Path, arguments: list[str], ast: list[list[Path]], build: list[Path] | None) -> None:
            trace.write_bytes(b"")
            roles.write_text("")
            result = subprocess.run(["bash", runner, *arguments], cwd=runner.parent, env=env, capture_output=True, text=True)
            self.assertEqual(result.returncode, 79 if build else 0, result.stderr)
            calls = trace.read_text().rstrip("\0").split("\0\0")
            expected = [policy, policy, *ast] + ([build] if build else [])
            self.assertEqual(len(calls), len(expected))
            if build is None:
                names = ["App", "Architecture", "LyricsWide", "Lyrics", "Performance", "Playback"]
            elif runner.parent.name == "Lyrics":
                names = ["LyricsWide", "Lyrics"]
            else:
                names = [runner.parent.name]
            expected_roles = ["SwiftPolicy", *names]
            self.assertEqual(roles.read_text().splitlines(), expected_roles)
            for index, (call, inputs) in enumerate(zip(calls, expected, strict=True)):
                command = strict + ["-parse-as-library"]
                if index == 0:
                    command.extend(["-I", host, "-L", host, "-Xlinker", "-rpath", "-Xlinker", host,
                                    "-o", "scratch/swift/SwiftPolicy"])
                elif index == 1:
                    command.extend(["-dump-ast", "-j", "4", "-module-name", "SwiftPolicy", "-I", host])
                else:
                    final = build is not None and index == len(expected) - 1
                    typecheck = arguments == ["--typecheck"]
                    if final:
                        command.append("-typecheck" if typecheck else "-O")
                    else:
                        command.extend(["-dump-ast", "-j", "4", "-module-name", "Muzika"])
                    command.extend(["-target", "arm64-apple-macosx27.0"])
                    if inputs == suites["Playback"]:
                        command.extend(["-D", "MUZIKA_PLAYBACK_TESTS"])
                    if final:
                        name = runner.parent.name
                        command.extend(["-module-cache-path", name])
                        if not typecheck:
                            if name in ("Architecture", "Playback"):
                                command.append("-whole-module-optimization")
                            command.extend(["-o", f"scratch/{name.lower()}/{outputs[name]}"])
                command.extend(str(p.relative_to(self.root)) for p in inputs)
                actual = [normalize(p) for p in call.split("\0")]
                self.assertEqual(actual, command)

        full = [app + [main], suites["Architecture"], suites["Lyrics"], lyrics, suites["Performance"], suites["Playback"]]
        verify(self.root / "Scripts/check-swift.sh", [], full, None)
        (self.root / "Tests/SwiftPolicy/check.py").write_text(
            'from pathlib import Path\nPath(__file__).with_name("called").touch(exist_ok=False)\n')
        marker = self.root / "Tests/SwiftPolicy/called"
        verify(self.root / "Scripts/check-swift.sh", ["--test"], full, None)
        marker.unlink()
        run = self.root / "test run"
        run.mkdir()
        env["MUZIKA_TEST_RUN"] = str(run)
        verify(self.root / "Scripts/check-swift.sh", ["--test", str(run)], full, None)
        self.assertTrue(marker.is_file() and (run / "RunValidator").is_file())
        for suite in RUNNERS:
            runner = self.root / "Tests" / suite / "run.sh"
            checks = [suites[suite], lyrics] if suite == "Lyrics" else [suites[suite]]
            verify(runner, [] if suite == "Architecture" else ["--build-only"], checks, checks[-1])
            if suite == "Architecture":
                verify(runner, ["--typecheck"], checks, checks[-1])

        verifier.write_text("raise SystemExit(0)\n")
        partial = subprocess.run(["bash", self.root / "Scripts/check-swift.sh"], env=env, capture_output=True, text=True)
        self.assertNotEqual(partial.returncode, 0)
        self.assertIn("Incomplete source membership checks", partial.stderr)

    def test_runners_reject_before_compiling(self) -> None:
        path = "Tests/Architecture/Unapproved.swift"
        (self.root / path).write_text("nonisolated(unsafe) var counter = 0")
        for suite, arguments in (("Lyrics", ["--build-only"]), ("Architecture", ["--typecheck"]),
                                 ("Playback", ["--build-only"]), ("Performance", ["--build-only"])):
            runner = self.root / "Tests" / suite / "run.sh"
            result = subprocess.run(["bash", runner, *arguments], capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0, suite)
            self.assertIn(path, result.stderr, suite)

    def test_runner_overrides_cannot_select_partial_runs(self) -> None:
        (self.root / "Scripts/check-swift.sh").write_text("exit 72\n")
        for suite, variable, value in (
            ("Performance", "MUZIKA_PERFORMANCE_ACTIONS", "navigate.home"),
            ("Performance", "MUZIKA_PERFORMANCE_BUILD_ONLY", "1"),
            ("Playback", "MUZIKA_PLAYBACK_REVIEW_ONLY", "1"),
            ("Playback", "MUZIKA_PLAYBACK_CHARACTERIZE_BASELINE", "1"),
        ):
            with self.subTest(variable=variable):
                runner = self.root / "Tests" / suite / "run.sh"
                arguments = [str(self.root / "report")] if suite == "Performance" else ["--fixtures"]
                result = subprocess.run(["bash", runner, *arguments], capture_output=True, text=True,
                                        env={**os.environ, variable: value}, timeout=5)
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertIn("environment", result.stderr)
                self.assertFalse((self.root / "report").exists())

    def test_runner_modes_are_explicit(self) -> None:
        (self.root / "Scripts/check-swift.sh").write_text("exit 72\n")
        for suite, args in (
            ("Architecture", ["--typechek"]),
            ("Architecture", ["--typecheck", "extra"]),
            ("Performance", ["--build-only", "extra"]),
            ("Performance", [str(self.root / "report"), "partial"]),
            ("Performance", [str(self.root / "report"), ""]),
            ("Playback", [""]),
            ("Playback", ["--fixtures", "extra"]),
            ("Playback", ["transport"]),
            ("Lyrics", [""]),
            ("Architecture", [""]),
        ):
            with self.subTest(suite=suite, args=args):
                runner = self.root / "Tests" / suite / "run.sh"
                result = subprocess.run(["bash", runner, *args], capture_output=True, text=True, timeout=5)
                self.assertEqual(result.returncode, 2, result.stderr)

    def test_full_policy_rejects_selection(self) -> None:
        for arguments in (["-k", "test_unittest_treats_warnings_as_errors"],
                          ["SwiftPolicyTests.test_unittest_treats_warnings_as_errors"]):
            with self.subTest(arguments=arguments), tempfile.TemporaryDirectory() as run:
                result = subprocess.run([sys.executable, "-Werror", "-I", ROOT / "Tests/SwiftPolicy/check.py",
                                         CHECK, *arguments], capture_output=True, text=True, timeout=15,
                                        env={**os.environ, "MUZIKA_TEST_RUN": run})
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("Unexpected policy test arguments", result.stderr)
                self.assertFalse((Path(run) / "SwiftPolicy").exists())

    def test_run_evidence(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            run = Path(folder)
            self.write_evidence(run)
            self.verify_evidence(run, True)
            home = run / "home.json"
            original = home.read_text()
            for report in ("[{}]", "[]", "{", (run / "suite.json").read_text(),
                           original.replace("scroll_up", "scroll_down"),
                           original.replace(run.name, "old-run"), original.replace('"iteration": 1', '"iteration": 2')):
                with self.subTest(report=report[:50]):
                    self.assertNotEqual(report, original)
                    home.write_text(report)
                    self.verify_evidence(run, False)
            home.write_text(original)
            for item in list(run.iterdir()):
                if item.is_file():
                    saved = item.read_bytes()
                    item.unlink()
                    self.verify_evidence(run, False)
                    item.write_bytes(saved)

    def verify_evidence(self, run: Path, accepted: bool) -> None:
        result = subprocess.run([CHECK, "--verify-run", run], capture_output=True, text=True)
        self.assertEqual(result.returncode == 0, accepted, result.stderr)
        if not accepted:
            self.assertIn("error:", result.stderr)

    def write_evidence(self, run: Path) -> None:
        for mode in ("home", "suite"):
            names = subprocess.check_output([CHECK, "--performance-plan", mode], text=True).splitlines()
            report = [{"action": name, "iteration": 1, "runID": run.name} for name in names]
            self.assertTrue(report)
            (run / f"{mode}.json").write_text(json.dumps(report))
        for name in ("Architecture", "Lyrics", "Playback", "Fixtures", "SwiftPolicy"):
            (run / name).write_text(run.name)

    def test_complete_run_rejects_early_success(self) -> None:
        runner = self.root / "Tests/run.sh"
        self.assertTrue(runner.is_file(), "Missing complete local test runner")
        scripts = {
            "Scripts/check-swift.sh": '[[ "$1" == --test ]] || exit 3\n' + self.receipt("SwiftPolicy") +
                                      f'\nln "{CHECK}" "$2/RunValidator"\n',
            "Tests/Architecture/run.sh": self.receipt("Architecture"),
            "Tests/Lyrics/run.sh": self.receipt("Lyrics"),
            "Tests/Playback/run.sh": self.receipt("Fixtures") + "\n" + self.receipt("Playback"),
            "Tests/Performance/run.sh": 'sed "s/EXAMPLE_RUN/${MUZIKA_TEST_RUN##*/}/g" "$2.json" > "$1"',
        }
        example = self.root / "EXAMPLE_RUN"
        example.mkdir()
        self.write_evidence(example)
        for mode in ("home", "suite"):
            shutil.copy(example / f"{mode}.json", self.root)
        for path, body in scripts.items():
            (self.root / path).write_text("set -euo pipefail\n" + body + "\n")

        def run() -> subprocess.CompletedProcess[str]:
            return subprocess.run(["bash", runner], cwd=self.root, capture_output=True, text=True, timeout=15)

        complete = run()
        self.assertEqual(complete.returncode, 0, complete.stderr)
        self.assertIn("All checks passed", complete.stdout)
        for path, body in scripts.items():
            for mutation in ("exit 0", "echo 'All checks passed'", body + "\nexit 9"):
                with self.subTest(path=path, mutation=mutation[:20]):
                    (self.root / path).write_text("set -euo pipefail\n" + mutation + "\n")
                    result = run()
                    self.assertNotEqual(result.returncode, 0, result.stdout)
                    (self.root / path).write_text("set -euo pipefail\n" + body + "\n")

    @staticmethod
    def receipt(name: str) -> str:
        return 'printf %s "${MUZIKA_TEST_RUN##*/}" > "$MUZIKA_TEST_RUN/' + name + '"'

    def test_early_tool_exit_is_not_a_completed_analysis(self) -> None:
        self.replace("Scripts/check-tools.sh", "exec >&2", 'exec >&2\nif [[ -d "$1" ]]; then exit 0; fi')
        (self.root / "Scripts/Incomplete.swift").write_text("let incomplete: Int = false\n")
        result = subprocess.run(["bash", self.root / "Scripts/check-swift.sh", "Architecture"],
                                capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Incomplete tool checks", result.stderr)

    def test_baseline_and_harmless_text(self) -> None:
        self.verify()
        (self.root / "Tests/Architecture/Text.swift").write_text(
            'let example = #"@unchecked Sendable nonisolated(unsafe) @preconcurrency"#\n'
            '/* outer /* @preconcurrency */ @unchecked Sendable */\n')
        self.verify()

    def test_unittest_treats_warnings_as_errors(self) -> None:
        with self.assertRaises(RuntimeWarning):
            warnings.warn("policy probe", RuntimeWarning)

    def test_python_warning_stops_each_runner(self) -> None:
        probe = ('import warnings\nwarnings.warn("runner probe", RuntimeWarning)\n'
                 'raise SystemExit("continued after warning")\n')
        (self.root / "Tests/SwiftPolicy/check.py").write_text(probe)
        (self.root / "Tests/Playback/stereo.py").write_text(probe)
        for path, option in (("Scripts/check-swift.sh", "--test"), ("Tests/Playback/run.sh", "--fixtures")):
            with self.subTest(path=path):
                result = subprocess.run(["bash", self.root / path, option], capture_output=True, text=True,
                                        env={**os.environ, "PYTHONWARNINGS": "default", "TMPDIR": str(self.root)})
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("RuntimeWarning: runner probe", result.stderr)
                self.assertIn("Traceback", result.stderr)
                self.assertNotIn("continued after warning", result.stderr)

    def test_untyped_sources(self) -> None:
        (self.root / "Tests/SwiftPolicy/check.py").write_text(
            "from typing import Any\nimport json\nfrom missing_package import Record\n"
            "def untyped(value): return value\n"
            "def explicit(value: Any) -> int: return 1\n"
            "def imported(value: Record) -> int: return 2\n"
            "inferred = json.loads('1')\n")
        result = subprocess.run(["bash", self.root / "Scripts/check-swift.sh"], capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Tests/SwiftPolicy/check.py:", result.stderr)
        for diagnostic in ("no-untyped-def", "explicit-any", "no-any-unimported", "has type"):
            self.assertIn(diagnostic, result.stderr + result.stdout)

    def run_python_probe(self, source: str) -> subprocess.CompletedProcess[str]:
        (self.root / "Tests/SwiftPolicy/check.py").write_text(source)
        self.verify()
        return subprocess.run(["bash", self.root / "Scripts/check-swift.sh"], capture_output=True, text=True)

    def test_no_type_check_is_rejected(self) -> None:
        result = self.run_python_probe("from typing import no_type_check\n@no_type_check\ndef read() -> int: return 'bad'\n")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Tests/SwiftPolicy/check.py:1: unchecked typing import", result.stderr)

    def test_cast_cannot_mask_unchecked_data(self) -> None:
        result = self.run_python_probe("import json, typing\nvalue: object = typing.cast(int, json.loads('false'))\n")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Tests/SwiftPolicy/check.py:2: unchecked typing directive", result.stderr)

    def test_annotation_cannot_mask_unchecked_data(self) -> None:
        result = self.run_python_probe("import json\nvalue: int = json.loads('false')\n")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Tests/SwiftPolicy/check.py:2: validate dynamic data as object before narrowing", result.stderr)

    def test_unchecked_defaults(self) -> None:
        for prefix in ("", "*, "):
            with self.subTest(prefix=prefix):
                result = self.run_python_probe(
                    f"import json\ndef read({prefix}n: int = json.loads('null')) -> int: return n + 1\n")
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("Tests/SwiftPolicy/check.py:2: validate dynamic data as object before narrowing", result.stderr)

    def test_checked_default(self) -> None:
        result = self.run_python_probe("import json\ndef read(n: object = json.loads('1')) -> int:\n"
                                       "    if not isinstance(n, int): raise ValueError('bad input')\n    return n + 1\n")
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        self.assertIn("Success: no issues found", result.stderr)

    def test_checked_object_boundary(self) -> None:
        result = self.run_python_probe("import json\nvalue: object = json.loads('1')\n"
                                       "if not isinstance(value, int): raise ValueError('bad input')\n"
                                       "checked: int = value\n")
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        self.assertIn("Success: no issues found", result.stderr)

        self.assertEqual(result.stdout, "", "Checks must leave stdout available for build paths")

    def test_optional_mypy_diagnostics(self) -> None:
        source = ("from typing import Self\n"
                  "class Base:\n    field: float = 1.0\n    def run(self) -> None: pass\n"
                  "class Child(Base):\n    field: int = 0\n    def run(self) -> None: pass\n"
                  "    def copy(self: Self) -> Self: return self\n"
                  "def choose(value: bool) -> None:\n    match value:\n        case True: pass\n"
                  "reveal_type(Child)\n")
        result = self.run_tool_probe(source)
        self.assertNotEqual(result.returncode, 0)
        for code in ("explicit-override", "mutable-override", "redundant-self", "exhaustive-match", "unimported-reveal"):
            self.assertIn(f"[{code}]", result.stderr)

    def run_tool_probe(self, source: str) -> subprocess.CompletedProcess[str]:
        (self.root / "Tests/SwiftPolicy/check.py").write_text(source)
        with tempfile.TemporaryDirectory() as scratch:
            return subprocess.run(["bash", self.root / "Scripts/check-tools.sh", scratch], capture_output=True, text=True)

    def test_direct_script_bypasses(self) -> None:
        cases = ('#' + ' mypy: ignore-errors\nvalue: int = "wrong"\n',
                       'value: int = "wrong"  #' + ' type: ignore[assignment]\n',
                       'import warnings as w\nw.simplefilter("ignore")\n',
                       'import typing\nmodule = typing\nvalue = module.cast(int, "wrong")\n')
        reasons = ("1: inline type-checking override", "1: inline type-checking override",
                   "2: unchecked typing directive", "2: rebinding a check module")
        for source, reason in zip(cases, reasons, strict=True):
            with self.subTest(source=source):
                result = self.run_tool_probe(source)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(f"Tests/SwiftPolicy/check.py:{reason}", result.stderr)

    def test_weakened_tools(self) -> None:
        path = "Scripts/check-tools.sh"
        self.assertTrue((ROOT / path).is_file(), "Missing tool checks")
        for flag in ("--xml-report", "--strict", "--disallow-any-expr", "--disallow-any-explicit",
                     "--disallow-any-unimported", "--disallow-any-decorated",
                     "--enable-error-code ignore-without-code", "--enable-error-code unused-awaitable",
                     "--enable-error-code possibly-undefined", "--enable-error-code redundant-expr",
                     "--enable-error-code truthy-bool", "--enable-error-code truthy-iterable",
                     "--enable-error-code explicit-override", "--enable-error-code mutable-override",
                     "--enable-error-code redundant-self", "--enable-error-code unimported-reveal",
                     "--enable-error-code exhaustive-match", "--enable-error-code deprecated"):
            with self.subTest(flag=flag):
                self.replace(path, flag + " ", "")
                self.verify(path)

    def test_unsafe_shell(self) -> None:
        (self.root / "Tests/bad.sh").write_text("#!/bin/bash\necho $1\n")
        result = subprocess.run(["bash", self.root / "Scripts/check-swift.sh"], capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("SC2086", result.stderr + result.stdout)

    def test_rejects_reused_environment(self) -> None:
        scratch = self.root / "scratch"
        (scratch / "tools").mkdir(parents=True)
        result = subprocess.run(["bash", self.root / "Scripts/check-tools.sh", scratch],
                                capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("tools", result.stderr)

    def test_rejects_changed_installer_hash(self) -> None:
        lock = self.root / "Scripts/pip.lock"
        lock.write_text(lock.read_text().split("sha256:")[0] + "sha256:" + "0" * 64 + "\n")
        result = subprocess.run(["bash", self.root / "Scripts/check-tools.sh", self.root / "scratch"],
                                capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("hashes", result.stderr.lower())

    def test_pipefail_rejects_early_exit(self) -> None:
        (self.root / "Tests/race.sh").write_text(
            "#!/bin/bash\nset -euo pipefail\nprintf '%s\\n' true false | grep -qx true\n")
        result = subprocess.run(["bash", self.root / "Scripts/check-tools.sh", self.root / "scratch"],
                                capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("SC2337", result.stderr)

    def test_python_invocations_require_strict_warnings(self) -> None:
        for path in ("Scripts/check-swift.sh", "Tests/Playback/run.sh", "Scripts/check-tools.sh"):
            for invocation in ("python3", "python3 -Wdefault", "python3 -Werror -Wignore"):
                with self.subTest(path=path, invocation=invocation):
                    self.replace(path, "python3.15 -Werror", invocation)
                    self.verify(path)
            shutil.copy(ROOT / path, self.root / path)

    def test_no_mailbox_exemption(self) -> None:
        (self.root / SPECTRUM).write_text("nonisolated final class SpectrumMailbox: @unchecked Sendable {}")
        self.verify(SPECTRUM)

    def test_same_count_different_declaration(self) -> None:
        (self.root / SPECTRUM).write_text("final class DifferentMailbox: @unchecked Sendable {}")
        self.verify(SPECTRUM)

    def test_same_count_different_file(self) -> None:
        (self.root / "Tests/Architecture/Moved.swift").write_text("final class SpectrumMailbox: @unchecked Sendable {}")
        self.verify("Tests/Architecture/Moved.swift")

    def test_duplicate_and_nested_declarations(self) -> None:
        for declaration in ("final class SpectrumMailbox: @unchecked Sendable {}",
                            "enum Other { final class SpectrumMailbox: @unchecked Sendable {} }"):
            with self.subTest(declaration=declaration):
                (self.root / SPECTRUM).write_text((ROOT / SPECTRUM).read_text() + declaration)
                self.verify(SPECTRUM)

    def test_nested_class_cannot_replace_top_level_exception(self) -> None:
        (self.root / SPECTRUM).write_text("enum Other { final class SpectrumMailbox: @unchecked Sendable {} }")
        self.verify(SPECTRUM)

    def test_forced_operations(self) -> None:
        path = "Tests/Architecture/Forced.swift"
        (self.root / path).write_text("let negated = try !predicate()")
        self.verify()
        for source in ("let value = try! load()", "let value = try! /* gap */ load()"):
            with self.subTest(source=source):
                (self.root / path).write_text(source)
                self.verify(path)

    def test_optional_unwrapping(self) -> None:
        path = "Tests/Architecture/Forced.swift"
        (self.root / path).write_text('let message = "ok!"\nlet flag = !enabled && lhs != rhs')
        self.verify()
        for source in ("let value = item!", "var item: String!", "let item = value!.first",
                       "struct Probe { init!() {} }", "class Probe { required init!(flag: Bool) {} }",
                       'let text = "\\(item!)"', "#if false\nlet value = item!\n#endif"):
            with self.subTest(source=source):
                (self.root / path).write_text(source)
                self.verify(path)

    def test_forced_cast(self) -> None:
        path = "Tests/Architecture/Forced.swift"
        (self.root / path).write_text("let lines = result as! [String]")
        self.verify(path)

    def test_reviewed_storage_cannot_expand(self) -> None:
        for path, name in ((SPECTRUM, "SpectrumFFT"),
                           ("Modules/Library/LibrarySourceWatcher.swift", "LibrarySourceWatcher")):
            declaration = f"@safe final class {name} {{"
            for member in ("var extra: UnsafeRawPointer?",
                           "func read(_ p: UnsafePointer<Int>) -> Int { unsafe p.pointee }"):
                with self.subTest(path=path, member=member):
                    self.replace(path, declaration, declaration + "\n    " + member)
                    self.verify(path)
            (self.root / path).write_text((ROOT / path).read_text() +
                                          f"extension {name} {{ func read(_ p: UnsafePointer<Int>) -> Int {{ unsafe p.pointee }} }}")
            self.verify(path)
            shutil.copy(ROOT / path, self.root / path)

    def test_framework_exception_requires_exact_signature(self) -> None:
        path = "Tests/Architecture/ArchitectureCheck.swift"
        self.replace(path, "override func object(forKey defaultName: String) -> Any?",
                     "override func object(forKey defaultName: Any) -> Any?")
        self.verify(path)

    def test_application_and_test_exceptions(self) -> None:
        for directory in ("App", "Tests/Architecture"):
            path = directory + "/Extra.swift"
            for source in ("@unsafe func bypass() {}", "class C { unowned(unsafe) var object: C? }",
                           "let erased = unsafe unsafeBitCast(1, to: Double.self)", "let x = item.unsafelyUnwrapped",
                           "@preconcurrency import AVFAudio",
                           "extension Extra: @preconcurrency Equatable {}",
                           "nonisolated /* gap */ ( unsafe ) var shared = 0",
                           "struct Extra: @unchecked\n Swift.Sendable {}",
                           "extension Extra: @unchecked /* gap */ Sendable {}",
                           "@diagnose(DeprecatedDeclaration, as: ignored) func f() {}",
                           "@diagnose(DeprecatedDeclaration, as: warning) func f() {}"):
                with self.subTest(path=path, source=source):
                    (self.root / path).write_text(source)
                    self.verify(path)
            (self.root / path).unlink()

    def test_tool_directories_cannot_opt_out(self) -> None:
        directory = self.root / "Tools"
        directory.mkdir()
        (directory / "Probe.py").write_text("#" + " mypy: disallow-untyped-defs=False\ndef fn(arg): return 1\n")
        self.verify("Tools/Probe.py")

    def test_missing_policy_phase(self) -> None:
        for before, after in (("alwaysOutOfDate = 1", "alwaysOutOfDate = 0"),
                              ("buildPhases = (000000000000000000000015,", "buildPhases = ("),
                              ("Scripts/check-swift.sh", "Scripts/other.sh")):
            with self.subTest(before=before):
                self.replace(PROJECT, before, after)
                self.verify(PROJECT)

    def test_detached_runners(self) -> None:
        for suite in RUNNERS:
            path = f"Tests/{suite}/run.sh"
            command = 'bash "${root}/Scripts/check-swift.sh" ' + suite
            for before, after in ((command, "true"), (command, command + " || true"),
                                  ("set -euo pipefail", "set -u")):
                with self.subTest(suite=suite, after=after):
                    self.replace(path, before, after)
                    self.verify(path)
            shutil.copy(ROOT / path, self.root / path)

    def test_disabled_analysis(self) -> None:
        for path, target in (("Scripts/check-tools.sh", '"${scripts[@]}"'),
                             ("Scripts/check-tools.sh", 'Scripts/check_types.py "$1/report" "${modules[@]}"'),
                             ("Scripts/check-swift.sh", '"${scratch}/SwiftPolicy" "${root}"'),
                             ("Scripts/check-swift.sh", '"${scratch}/SwiftPolicy" --types "${root}" "${sources[@]}" < "${scratch}/bindings"')):
            with self.subTest(target=target):
                self.replace(path, target, target + " || true")
                self.verify(path)
            shutil.copy(ROOT / path, self.root / path)

    def test_unchecked_sources(self) -> None:
        for path, source in (("Tests/Lost.swift", "let value: Int = false"),
                             ("Scripts/lost", "#!/bin/bash\necho $1"),
                             ("Tests/lost.pyw", "def read(x): return x"),
                             ("Tests/other.bash", "echo $1")):
            with self.subTest(path=path):
                (self.root / path).write_text(source)
                self.verify(path)
                (self.root / path).unlink()

    def test_linked_source(self) -> None:
        path = "Tests/linked.py"
        (self.root / path).symlink_to(self.root / "Tests/Playback/stereo.py")
        self.verify(path)

    def test_driver_overrides(self) -> None:
        for key, value in (("ADDITIONAL_SWIFT_DRIVER_FLAGS", "-Wwarning StrictMemorySafety"),
                           ("OTHER_SWIFT_FLAGS", "@hidden.rsp")):
            with self.subTest(key=key):
                self.verify(key, **{key: value})

    def test_disabled_script_analysis(self) -> None:
        path = "Scripts/check-swift.sh"
        command = 'bash "${root}/Scripts/check-tools.sh" "${scratch}"'
        self.replace(path, command, "# " + command)
        self.verify(path)

    def test_memory_settings(self) -> None:
        for key, value in (("SWIFT_STRICT_MEMORY_SAFETY", "NO"), ("SWIFT_STRICT_CONCURRENCY", "minimal"),
                           ("OTHER_SWIFT_FLAGS", "-strict-memory-safety:migrate")):
            with self.subTest(key=key):
                self.verify(key, **{key: value})
        for setting in ("SWIFT_STRICT_MEMORY_SAFETY = YES;", "SWIFT_STRICT_CONCURRENCY = complete;"):
            with self.subTest(setting=setting):
                self.replace(PROJECT, setting, "")
                self.verify(PROJECT)

    def test_type_erasure(self) -> None:
        path = "Tests/Architecture/Boundary.swift"
        (self.root / path).write_text('let message = "Any"\nlet error: (any Error)? = nil')
        self.verify()
        for source in ("var data: Any?", "typealias Hidden = [String: Any]", "let data = 1 as Any",
                       "@safe struct Hidden { let pointer: UnsafeRawPointer }"):
            with self.subTest(source=source):
                (self.root / path).write_text(source)
                self.verify(path)

    def test_unsafe_code_stops_compilation(self) -> None:
        path = self.root / "Scripts/UnsafeProbe.swift"
        path.write_text("func read(_ pointer: UnsafePointer<Int>) -> Int { pointer.pointee }")
        result = subprocess.run(["bash", self.root / "Scripts/check-swift.sh"], capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("UnsafeProbe.swift", result.stderr)
        self.assertIn("StrictMemorySafety", result.stderr)

    def test_inferred_closure_parameter(self) -> None:
        source = ("import Foundation\nfunc probe() {\n"
                  "    UserDefaults.standard.dictionaryRepresentation().values.forEach { item in print(item) }\n}\n")
        (self.root / "App/Probe.swift").write_text(source)
        result = subprocess.run(["bash", self.root / "Scripts/check-swift.sh"], capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Any", result.stderr)
        self.assertIn("Probe.swift", result.stderr)

    def test_inferred_type_erasure(self) -> None:
        source = "import Foundation\nfunc probe() { let item = UserDefaults.standard.object(forKey: \"value\"); print(item as? Int ?? 0) }"
        (self.root / "App/Probe.swift").write_text(source)
        result = subprocess.run(["bash", self.root / "Scripts/check-swift.sh"], capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Any", result.stderr)
        self.assertIn("Probe.swift", result.stderr)

    def test_direct_memory_flags(self) -> None:
        path = "Scripts/check-swift.sh"
        for flag in ("-strict-memory-safety", "-strict-concurrency=complete", "-require-explicit-sendable",
                     "-warn-implicit-overrides", "-enable-upcoming-feature ExistentialAny",
                     "-enforce-exclusivity=checked"):
            with self.subTest(flag=flag):
                self.replace(path, flag, "")
                self.verify(path)

    def test_required_safety_settings(self) -> None:
        for key, value in (("SWIFT_ENFORCE_EXCLUSIVE_ACCESS", "off"), ("SWIFT_DISABLE_SAFETY_CHECKS", "YES"),
                           ("SWIFT_UPCOMING_FEATURE_EXISTENTIAL_ANY", "MIGRATE"),
                           ("SWIFT_OPTIMIZATION_LEVEL", "-Ounchecked"), ("OTHER_SWIFT_FLAGS", "")):
            with self.subTest(key=key):
                self.verify(key, **{key: value})

    def test_runner_cannot_append_unsafe_flags(self) -> None:
        path = "Scripts/check-swift.sh"
        for flag in ("@flags.rsp", '"@flags.rsp"', "-DMUZIKA_PLAYBACK_TESTS", "-enforce-exclusivity=none", "-remove-runtime-asserts", "-disable-availability-checking",
                     "-disable-upcoming-feature ExistentialAny", "-assert-config Unchecked"):
            with self.subTest(flag=flag):
                self.replace(path, "compile_swift -O", "compile_swift -O " + flag)
                self.verify(path)

    def test_standalone_existential(self) -> None:
        path = "Tests/Lyrics/Probe.swift"
        (self.root / path).write_text("protocol P {}\nfunc consume(_ value: P) {}")
        result = subprocess.run(["bash", self.root / "Scripts/check-swift.sh", "Lyrics"], capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Probe.swift", result.stderr)
        self.assertIn("ExistentialAny", result.stderr)

    def test_project_settings(self) -> None:
        for before, after in (("SWIFT_VERSION = 6.0;", "SWIFT_VERSION = 5.0;"),
                              ("SWIFT_VERSION = 6.0;", ""),
                              ("SWIFT_TREAT_WARNINGS_AS_ERRORS = YES;", ""),
                              ("SWIFT_TREAT_WARNINGS_AS_ERRORS = YES;", "SWIFT_TREAT_WARNINGS_AS_ERRORS = NO;"),
                              ("PRODUCT_NAME =", "SWIFT_SUPPRESS_WARNINGS = YES; PRODUCT_NAME ="),
                              ("PRODUCT_NAME =", 'OTHER_SWIFT_FLAGS = "-suppress-warnings"; PRODUCT_NAME =')):
            with self.subTest(after=after):
                self.replace(PROJECT, before, after)
                self.verify(PROJECT)

    def test_effective_build_settings(self) -> None:
        for key, value in (("SWIFT_VERSION", "5.0"), ("SWIFT_TREAT_WARNINGS_AS_ERRORS", "NO"),
                           ("SWIFT_SUPPRESS_WARNINGS", "YES"), ("OTHER_SWIFT_FLAGS", "-no-warnings-as-errors"),
                           ("SWIFT_WARNINGS_AS_WARNINGS_GROUPS", "DeprecatedDeclaration")):
            with self.subTest(key=key):
                self.verify(key, **{key: value})

    def test_configuration_override(self) -> None:
        (self.root / "Version.xcconfig").write_text("SWIFT_SUPPRESS_WARNINGS[sdk=macosx*] = YES\n")
        self.verify("Version.xcconfig")

    def test_compiler_invocations(self) -> None:
        path = "Scripts/check-swift.sh"
        for flag in ("-swift-version 5 -warnings-as-errors", "-swift-version 6", "-warnings-as-errors",
                     "-swift-version 6 -warnings-as-errors -suppress-warnings",
                     "-swift-version 6 -warnings-as-errors -no-warnings-as-errors",
                     "-swift-version 6 -warnings-as-errors -Wwarning DeprecatedDeclaration",
                     "-swift-version 6 -warnings-as-errors -swift-version 5"):
            with self.subTest(flag=flag):
                self.replace(path, "-swift-version 6 -warnings-as-errors -strict-concurrency=complete -strict-memory-safety", flag)
                self.verify(path)

    def test_extra_invocation_does_not_inherit_other_commands_flags(self) -> None:
        compiler_call = next(line for line in (ROOT / "Scripts/check-swift.sh").read_text().splitlines()
                             if "xcrun swiftc" in line)
        for suite in RUNNERS:
            path = f"Tests/{suite}/run.sh"
            for compiler in ("xcrun swiftc", "/usr/bin/swiftc", '"$toolchain/bin/swiftc"', "true;swiftc", compiler_call):
                with self.subTest(suite=suite, compiler=compiler):
                    source = (ROOT / path).read_text()
                    (self.root / path).write_text(source + f"\n{compiler} -typecheck Other.swift\n")
                    self.verify(path)
            shutil.copy(ROOT / path, self.root / path)

    def test_only_real_diagnostic_demotions_are_rejected(self) -> None:
        (self.root / "Tests/Architecture/Strict.swift").write_text(
            '@diagnose(DeprecatedDeclaration, as: error, reason: "warning") func f() {}')
        self.verify()

    def test_unreadable_source_tree_is_an_error(self) -> None:
        (self.root / "Tests").rename(self.root / "MissingTests")
        self.verify("Tests")


class MembershipTests(PolicyFixture):
    def membership(self, *args: str, reject: str = "") -> None:
        program = self.root / "Scripts/check_membership.py"
        run = subprocess.run([sys.executable, "-Werror", "-I", program, *args], capture_output=True, text=True)
        if reject:
            self.assertNotEqual(run.returncode, 0)
            self.assertIn(reject, run.stderr)
        else:
            self.assertEqual(run.returncode, 0, run.stderr)

    def test_synchronized_groups(self) -> None:
        ids = [f"{i:024X}" for i in (1, 22, 23, 24)]
        group = ids[0]
        members = "fileSystemSynchronizedGroups = (" + ",".join(ids) + ",);"
        for name, identifier in zip((*SOURCE_ROOTS, "Resources"), ids, strict=True):
            for source, replacement in ((members, members.replace(identifier + ",", "")),
                                        (f'"$(SRCROOT)/{name}",', ""), (f"path = {name};", "path = elsewhere;")):
                with self.subTest(root=name, source=source):
                    self.replace(PROJECT, source, replacement)
                    self.verify(PROJECT)
        for before, after in (
            (members, "fileSystemSynchronizedGroups = ();"),
            (members, f"fileSystemSynchronizedGroups = ({group},{group},);"),
            (f"children = ({group},", "children = ("),
            ("path = UI;", "path = UI; exceptions = (000000000000000000000003,);"),
            ("PBXSourcesBuildPhase; buildActionMask = 2147483647; files = ();",
             f"PBXSourcesBuildPhase; buildActionMask = 2147483647; files = ({group},);"),
            ("PRODUCT_NAME =", "EXCLUDED_SOURCE_FILE_NAMES = ButtonPointer.swift; PRODUCT_NAME ="),
        ):
            with self.subTest(after=after):
                self.replace(PROJECT, before, after)
                self.verify(PROJECT)
        shutil.copy(ROOT / PROJECT, self.root / PROJECT)
        self.verify("EXCLUDED_SOURCE_FILE_NAMES", EXCLUDED_SOURCE_FILE_NAMES="ButtonPointer.swift")
        self.verify("INCLUDED_SOURCE_FILE_NAMES", INCLUDED_SOURCE_FILE_NAMES="MuzikaApp.swift")

    def test_membership_gate(self) -> None:
        for path in ("Scripts/check-swift.sh", "Scripts/package.sh"):
            self.replace(path, "Scripts/check_membership.py", "Scripts/other.py")
            self.verify(path)
            shutil.copy(ROOT / path, self.root / path)

    def test_former_source_paths(self) -> None:
        for path in (SPECTRUM, "Modules/Library/LibrarySourceWatcher.swift", "Modules/Lyrics/TimedLyricsScrollView.swift",
                     "Modules/NowPlaying/SmoothSeekSlider.swift", "Modules/NowPlaying/PlayerControls.swift",
                     "App/Window/MainWindow.swift"):
            former = "muzika/" + path.removeprefix("Modules/")
            destination = self.root / former
            destination.parent.mkdir(exist_ok=True, parents=True)
            shutil.copy(self.root / path, destination)
            with self.subTest(former=former):
                self.verify(former + ": error: Swift source is outside the checked modules")
            destination.unlink()

    def test_framework_parameter_paths(self) -> None:
        for path, fragment, parameter in (
            ("App/Window/MainWindow.swift", "}.map { token", "token"),
            ("Modules/NowPlaying/PlayerControls.swift", "}.map { token", "token"),
            ("Modules/NowPlaying/SmoothSeekSlider.swift", "override func setAccessibilityValue", "accessibilityValue"),
        ):
            source = self.root / path
            line = next(i for i, text in enumerate(source.read_text().splitlines(), 1) if fragment in text)
            for relative in (path, "muzika/" + path.removeprefix("Modules/"), "Other/" + path):
                with self.subTest(path=relative):
                    file = self.root / relative
                    if source != file:
                        file.parent.mkdir(parents=True, exist_ok=True)
                        shutil.copy(source, file)
                    dump = (f'(source_file "{file}"\n  (pattern_named type="Bool" "ready")\n'
                            f'  (parameter_list range=[{file}:{line}:1 - line:{line}:2]\n'
                            f'    (parameter "{parameter}" interface_type="Any")\n')
                    result = subprocess.run([CHECK, "--types", self.root, file], input=dump, text=True, capture_output=True)
                    if source == file:
                        self.assertEqual(result.returncode, 0, result.stderr)
                    else:
                        self.assertNotEqual(result.returncode, 0)
                        self.assertIn("Narrow closure parameter of type Any", result.stderr)
                        file.unlink()

    def test_source_inventory(self) -> None:
        self.membership("--inventory")
        for extra in ("Scripts/Probe.py", "Scripts/Leak.m", "Resources/Leak.swift", "Modules/Library/.Hidden.swift",
                      "Modules/Library/Nested/Leak.swift", "Modules/Library/Leak.m"):
            with self.subTest(extra=extra):
                path = self.root / extra
                path.parent.mkdir(exist_ok=True)
                path.touch()
                self.membership("--inventory", reject=path.name)
                path.unlink()
                if path.parent.name == "Nested":
                    path.parent.rmdir()
        source = self.root / "UI/ButtonPointer.swift"
        link = source.with_name("Link.swift")
        link.symlink_to(source)
        self.membership("--inventory", reject="Link.swift")
        link.unlink()
        source.rename(self.root / source.name)
        self.membership("--inventory", reject=source.name)
        self.verify(source.name)

    def test_typed_files(self) -> None:
        path = "App.swift"
        source = f'(source_file "{path}"\n  (pattern_named type="Bool" "active")\n'
        for inputs, dump, expected in (([path], source, 0), ([path, path], source, 1),
                                       ([path], source + source, 1), ([path], source + '(source_file "Other.swift"\n', 1)):
            with self.subTest(inputs=inputs, dump=dump):
                result = subprocess.run([CHECK, "--types", self.root, *inputs], input=dump, text=True, capture_output=True)
                self.assertEqual(result.returncode, expected, result.stderr)

    def test_application_graph(self) -> None:
        paths = sorted(self.sources(), key=os.fsencode)
        main = self.root / "App/MuzikaApp.swift"
        paths.remove(main)
        paths.append(main)
        dump = self.root / "application.ast"
        sources = [str(p) for p in paths]
        app = self.root / "Modules"
        origin = app / "Library/LibraryArtworkCache.swift"

        def probe(destination: str, binding: bool = True, reject: str = "") -> None:
            prefix = f'bind="Muzika.(file).Probe@{app}/{destination}:1:1"' if binding else ""
            with dump.open("w") as stream:
                for path in paths:
                    print(f'(source_file "{path}"', file=stream)
                    if path == origin:
                        print(f'  (type_unqualified_ident id="Probe" {prefix} decl_context=0x0)', file=stream)
                    if path.name == "LibraryStore.swift":
                        print(f'  (original_init=declref_expr decl="Muzika.(file).load@{app}/Lyrics/LyricsLoader.swift:1:1")', file=stream)
            self.membership("App", str(dump), *sources, reject=reject)

        probe("Library/AudioTrack.swift")
        valid = dump.read_text()
        reference = f'decl="Muzika.(file).load@{app}/Lyrics/LyricsLoader.swift:1:1"'
        identifier = f'bind="Muzika.(file).Probe@{app}/Library/AudioTrack.swift:1:1"'
        for old, new, detail in (
            (identifier, 'bind=""', "missing bind"),
            (identifier + " decl_context=0x0", "", "missing bind"),
            (identifier, identifier.replace(":1:1", ""), "unresolved project reference"),
            (reference, 'decl=""', "missing decl"),
            (reference, "", "missing decl"),
            (reference, reference.replace(":1:1", ""), "unresolved project reference"),
        ):
            with self.subTest(new=new):
                self.assertIn(old, valid)
                dump.write_text(valid.replace(old, new))
                self.membership("App", str(dump), *sources, reject=detail)
        probe("Library/AudioTrack.swift", binding=False, reject="missing bind")
        probe("Playback/PlaybackOccurrence.swift", reject="unexpected dependency")
        probe("Lyrics/LyricsDocument.swift", reject="unexpected dependency")
        self.membership("App", str(dump), *sources, sources[-1].upper(), reject="duplicate input")
        self.membership("App", str(dump), *reversed(sources), reject="expected")

    def test_package_membership(self) -> None:
        target = self.root / "Derived Data"
        generated = target / "DerivedSources/GeneratedAssetSymbols.swift"
        generated.parent.mkdir(parents=True)
        generated.write_text("import Foundation\n")
        listing = target / "Objects-normal/arm64/MUZIKA?.SwiftFileList"
        listing.parent.mkdir(parents=True)
        app = self.root

        def project_order(path: Path) -> tuple[int, int, str]:
            relative = path.relative_to(app)
            return SOURCE_ROOTS.index(relative.parts[0]), -len(relative.parts), relative.as_posix().casefold()

        tail = [app / "UI/LiquidGlassHover.swift", app / "App/MuzikaApp.swift", app / "App/SystemPlayback.swift"]
        paths = sorted((p for p in self.sources() if p not in tail), key=project_order) + tail
        files = [str(p) for p in paths + [generated]]
        resources = self.root / "bundle"
        shutil.copytree(app / "Resources/Localizations", resources)
        shutil.copy(app / "Resources/Branding/OkayegTitle.webp", resources)
        archive = resources / "Assets.car"
        archive.write_bytes(b"BOMStore")
        icon = resources / "AppIcon.icns"
        icon.write_bytes(b"icns")

        def reject(entries: list[str], reason: str) -> None:
            listing.write_text("\n".join(entries) + "\n")
            self.membership("--package", str(target), str(resources), reject=reason)

        reordered = files.copy()
        first = files.index(str(app / "UI/LiquidGlassHover.swift"))
        second = files.index(str(app / "App/MuzikaApp.swift"))
        reordered[first], reordered[second] = reordered[second], reordered[first]
        reject(reordered, "Xcode SwiftFileList: expected")
        reject(files[1:], "missing")
        reject(files + [files[0]], "duplicate input")
        other = generated.with_name("Other.swift")
        other.write_text("import Foundation\n")
        for form in ("plain", "escaped", "quoted"):
            def encode(value: Path, syntax: str = form) -> str:
                if syntax == "quoted":
                    return f'"{value}"'
                return str(value).replace(" ", "\\ ") if syntax == "escaped" else str(value)

            with self.subTest(form=form):
                reject(files[:-1] + [encode(other)], "unexpected [")
                generated.unlink()
                reject(files[:-1] + [encode(generated)], "missing Xcode source")
                generated.write_text("import Foundation\n")
        reject(files, "AppIcon.icns")
        icon.write_bytes(b"icns" + (16).to_bytes(4) + bytes(8))
        reject(files, "Assets.car")
        loc = resources / "ru.lproj/Localizable.strings"
        loc.write_text('"changed" = "value";\n')
        reject(files, "changed localization")
        loc.unlink()
        reject(files, "ru.lproj")
        (app / "Resources/Localizations/ru.lproj/Localizable.strings").unlink()
        self.membership("--inventory", reject="ru.lproj")


if __name__ == "__main__":
    run_directory = os.environ.get("MUZIKA_TEST_RUN")
    if run_directory and len(sys.argv) != 1:
        sys.exit("Unexpected policy test arguments")
    expected = unittest.TestLoader().loadTestsFromModule(sys.modules[__name__]).countTestCases()
    program = unittest.main(warnings="error", exit=False)
    outcome = program.result
    if not outcome.wasSuccessful() or outcome.skipped or outcome.expectedFailures or outcome.testsRun == 0:
        sys.exit(1)
    if run_directory:
        if outcome.testsRun != expected:
            sys.exit("Incomplete policy test run")
        directory = Path(run_directory)
        with (directory / "SwiftPolicy").open("x", encoding="utf-8") as receipt:
            receipt.write(directory.name)
