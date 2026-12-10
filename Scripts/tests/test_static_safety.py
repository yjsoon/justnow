"""Deterministic source safety checks for JustNow app code."""

from pathlib import Path
import re
import unittest


REPO_ROOT = Path(__file__).resolve().parents[2]
APP_DIR = REPO_ROOT / "JustNow"


def strip_comments(source: str) -> str:
    """Remove Swift // and /* */ comments outside string literals, preserving line count."""
    out: list[str] = []
    i = 0
    n = len(source)
    block_depth = 0
    in_line_comment = False
    in_string = False
    string_multiline = False
    string_hashes = 0

    while i < n:
        ch = source[i]

        if in_line_comment:
            if ch == "\n":
                in_line_comment = False
                out.append("\n")
            i += 1
            continue

        if block_depth > 0:
            if ch == "/" and i + 1 < n and source[i + 1] == "*":
                block_depth += 1
                i += 2
            elif ch == "*" and i + 1 < n and source[i + 1] == "/":
                block_depth -= 1
                i += 2
            else:
                if ch == "\n":
                    out.append("\n")
                i += 1
            continue

        if in_string:
            if string_multiline:
                if source.startswith('"""' + "#" * string_hashes, i):
                    end_token = '"""' + "#" * string_hashes
                    out.append(end_token)
                    i += len(end_token)
                    in_string = False
                    continue
            else:
                if ch == "\\" and string_hashes == 0 and i + 1 < n:
                    out.append(source[i : i + 2])
                    i += 2
                    continue
                if source.startswith('"' + "#" * string_hashes, i):
                    end_token = '"' + "#" * string_hashes
                    out.append(end_token)
                    i += len(end_token)
                    in_string = False
                    continue
            out.append(ch)
            i += 1
            continue

        # Raw / extended string delimiter: #"..."# or #"""..."""#
        if ch == "#":
            j = i
            while j < n and source[j] == "#":
                j += 1
            hashes = j - i
            if source.startswith('"""', j):
                out.append(source[i : j + 3])
                i = j + 3
                in_string = True
                string_multiline = True
                string_hashes = hashes
                continue
            if j < n and source[j] == '"':
                out.append(source[i : j + 1])
                i = j + 1
                in_string = True
                string_multiline = False
                string_hashes = hashes
                continue

        if source.startswith('"""', i):
            out.append('"""')
            i += 3
            in_string = True
            string_multiline = True
            string_hashes = 0
            continue

        if ch == '"':
            out.append('"')
            i += 1
            in_string = True
            string_multiline = False
            string_hashes = 0
            continue

        if ch == "/" and i + 1 < n and source[i + 1] == "/":
            in_line_comment = True
            i += 2
            continue

        if ch == "/" and i + 1 < n and source[i + 1] == "*":
            block_depth = 1
            i += 2
            continue

        out.append(ch)
        i += 1

    return "".join(out)


def find_raw_error_diagnostic_violations(source: str) -> list[tuple[int, str]]:
    """Return (line_no, snippet) pairs for DiagnosticsLog calls interpolating raw errors."""
    call_start = re.compile(
        r"(?:DiagnosticsLog\.shared\.log|diagnosticsLog\?\.log|logStorageDiagnostic)\s*\("
    )
    raw_error = re.compile(
        r"\\\(\s*[A-Za-z_]*[Ee]rror(?:\.localizedDescription)?\s*\)"
        r"|String\s*\(\s*describing\s*:\s*[A-Za-z_]*[Ee]rror\s*\)"
    )
    cleaned = strip_comments(source)
    violations: list[tuple[int, str]] = []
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
            violations.append((line_no, snippet.strip()))
    return violations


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
        violations: list[str] = []
        for path in swift_files(APP_DIR):
            for line_no, snippet in find_raw_error_diagnostic_violations(
                path.read_text(encoding="utf-8")
            ):
                rel = path.relative_to(REPO_ROOT)
                violations.append(f"{rel}:{line_no}: {snippet}")
        self.assertEqual(
            violations,
            [],
            "Route errors through DiagnosticsLogFormat.describe(...) before writing to diagnostics.log:\n"
            + "\n".join(violations),
        )

    def test_comment_stripper_preserves_urls_inside_string_literals(self):
        raw_with_url = 'Self.logStorageDiagnostic("Failed to read file:// frame: \\(error)")'
        self.assertEqual(len(find_raw_error_diagnostic_violations(raw_with_url)), 1)

        commented_out = '// Self.logStorageDiagnostic("Failed: \\(error)")'
        self.assertEqual(find_raw_error_diagnostic_violations(commented_out), [])

        sanitized = 'Self.logStorageDiagnostic("Failed to read file:// frame: \\(DiagnosticsLogFormat.describe(error))")'
        self.assertEqual(find_raw_error_diagnostic_violations(sanitized), [])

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
