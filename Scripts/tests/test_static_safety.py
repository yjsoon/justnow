"""Deterministic source safety checks for JustNow app code."""

from pathlib import Path
import re
import unittest


REPO_ROOT = Path(__file__).resolve().parents[2]
APP_DIR = REPO_ROOT / "JustNow"


def strip_comments(source: str) -> str:
    """Remove Swift // and /* */ comments while preserving line count."""
    def replace_block(match: re.Match[str]) -> str:
        return "\n" * match.group(0).count("\n")

    without_blocks = re.sub(r"/\*.*?\*/", replace_block, source, flags=re.DOTALL)
    return re.sub(r"//[^\n]*", "", without_blocks)


def swift_files(directory: Path) -> list[Path]:
    return sorted(directory.rglob("*.swift"))


class AppSourceSafetyTests(unittest.TestCase):
    def test_no_print_or_nslog_in_app_sources(self):
        pattern = re.compile(r"(?<![.\w])(?:print|debugPrint|NSLog)\s*\(")
        violations: list[str] = []
        for path in swift_files(APP_DIR):
            cleaned = strip_comments(path.read_text(encoding="utf-8"))
            for line_no, line in enumerate(cleaned.splitlines(), start=1):
                if pattern.search(line):
                    rel = path.relative_to(REPO_ROOT)
                    violations.append(f"{rel}:{line_no}: {line.strip()}")
        self.assertEqual(
            violations,
            [],
            "Use os.log Logger or DiagnosticsLog instead of print/NSLog in JustNow/:\n"
            + "\n".join(violations),
        )

    def test_diagnostics_log_calls_do_not_interpolate_raw_errors(self):
        # Scan multi-line DiagnosticsLog / logStorageDiagnostic calls for raw
        # `\(error)` or `String(describing: error)` bypassing DiagnosticsLogFormat.describe.
        call_start = re.compile(
            r"(?:DiagnosticsLog\.shared\.log|diagnosticsLog\?\.log|logStorageDiagnostic)\s*\("
        )
        raw_error = re.compile(
            r"\\\(\s*[A-Za-z_]*[Ee]rror(?:\.localizedDescription)?\s*\)"
            r"|String\s*\(\s*describing\s*:\s*[A-Za-z_]*[Ee]rror\s*\)"
        )
        violations: list[str] = []
        for path in swift_files(APP_DIR):
            cleaned = strip_comments(path.read_text(encoding="utf-8"))
            for match in call_start.finditer(cleaned):
                start = match.start()
                depth = 0
                end = start
                in_string = False
                escaped = False
                for idx in range(match.end() - 1, len(cleaned)):
                    ch = cleaned[idx]
                    if in_string:
                        if escaped:
                            escaped = False
                        elif ch == "\\":
                            escaped = True
                        elif ch == '"':
                            in_string = False
                        continue
                    if ch == '"':
                        in_string = True
                    elif ch == "(":
                        depth += 1
                    elif ch == ")":
                        depth -= 1
                        if depth == 0:
                            end = idx + 1
                            break
                snippet = cleaned[start:end]
                if raw_error.search(snippet):
                    line_no = cleaned.count("\n", 0, start) + 1
                    rel = path.relative_to(REPO_ROOT)
                    violations.append(f"{rel}:{line_no}: {snippet.strip()}")
        self.assertEqual(
            violations,
            [],
            "Route errors through DiagnosticsLogFormat.describe(...) before writing to diagnostics.log:\n"
            + "\n".join(violations),
        )

    def test_application_support_storage_path_is_centralised(self):
        allowed = {APP_DIR / "Storage" / "PrivateStorageProtection.swift"}
        pattern = re.compile(r"\.applicationSupportDirectory|Library/Application Support")
        violations: list[str] = []
        for path in swift_files(APP_DIR):
            if path in allowed:
                continue
            cleaned = strip_comments(path.read_text(encoding="utf-8"))
            for line_no, line in enumerate(cleaned.splitlines(), start=1):
                if pattern.search(line):
                    rel = path.relative_to(REPO_ROOT)
                    violations.append(f"{rel}:{line_no}: {line.strip()}")
        self.assertEqual(
            violations,
            [],
            "Use PrivateStorageProtection.defaultStorageDirectory so hosted XCTests never touch live history:\n"
            + "\n".join(violations),
        )


if __name__ == "__main__":
    unittest.main()
