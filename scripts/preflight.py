#!/usr/bin/env python3
"""DriveStream CI/local preflight validator (pure Python 3 stdlib).

Checks:
1. Required project structure & UIKit lifecycle (AppDelegate + SceneDelegate).
2. project.yml constraints (iOS 15.0, Swift 5.0, arm64, bundle ID, no entitlements block,
   exact pinned LGPL MPVKit version).
3. Signing/DriveStream.entitlements XML plist & 3 required TrollStore keys.
4. No `import Libmpv` outside Sources/Engine/.
5. No iOS 16+ / 17+ API usage outside `#available(iOS 16` / `@available(iOS 16` guards.
6. No hardcoded secrets / OAuth client IDs / tokens in repository files.
"""

from __future__ import annotations

import os
import plistlib
import re
import sys
from pathlib import Path
from typing import List, Tuple

REPO_ROOT = Path(__file__).resolve().parent.parent
SOURCES_DIR = REPO_ROOT / "Sources"
ENGINE_DIR = SOURCES_DIR / "Engine"
PROJECT_YML = REPO_ROOT / "project.yml"
ENTITLEMENTS_PLIST = REPO_ROOT / "Signing" / "DriveStream.entitlements"
WORKFLOW_YML = REPO_ROOT / ".github" / "workflows" / "build-ipa.yml"

EXPECTED_BUNDLE_ID = "com.rafi.drivestream"
EXPECTED_TEAM_ID = "A7X9K2M4P1"
EXPECTED_APP_ID = f"{EXPECTED_TEAM_ID}.{EXPECTED_BUNDLE_ID}"

# iOS 16+ / 17+ APIs that must never appear outside #available(iOS 16+) / @available(iOS 16+)
IOS16_PLUS_PATTERNS: List[Tuple[str, re.Pattern[str]]] = [
    ("NavigationStack (iOS 16+)", re.compile(r"\bNavigationStack\b")),
    ("NavigationSplitView (iOS 16+)", re.compile(r"\bNavigationSplitView\b")),
    ("navigationDestination (iOS 16+)", re.compile(r"\.navigationDestination\s*\(")),
    ("ShareLink (iOS 16+)", re.compile(r"\bShareLink\b")),
    ("LabeledContent (iOS 16+)", re.compile(r"\bLabeledContent\b")),
    ("ContentUnavailableView (iOS 17+)", re.compile(r"\bContentUnavailableView\b")),
    ("ViewThatFits (iOS 16+)", re.compile(r"\bViewThatFits\b")),
    ("Grid / GridRow (iOS 16+)", re.compile(r"\bGridRow\b")),
    ("Gauge (iOS 16+)", re.compile(r"\bGauge\s*\(")),
    ("PhotosPicker (iOS 16+)", re.compile(r"\bPhotosPicker\b")),
    ("PasteButton (iOS 16+)", re.compile(r"\bPasteButton\b")),
    ("requestGeometryUpdate (iOS 16+)", re.compile(r"\brequestGeometryUpdate\s*\(")),
    (
        "UIWindowScene.GeometryPreferences (iOS 16+)",
        re.compile(r"\bGeometryPreferences\b"),
    ),
    (
        "setNeedsUpdateOfSupportedInterfaceOrientations (iOS 16+)",
        re.compile(r"\bsetNeedsUpdateOfSupportedInterfaceOrientations\s*\("),
    ),
    (".presentationDetents (iOS 16+)", re.compile(r"\.presentationDetents\s*\(")),
    (".scrollContentBackground (iOS 16+)", re.compile(r"\.scrollContentBackground\s*\(")),
    (".scrollIndicators (iOS 16+)", re.compile(r"\.scrollIndicators\s*\(")),
    (".toolbarBackground (iOS 16+)", re.compile(r"\.toolbarBackground\s*\(")),
    (".defersSystemGestures (iOS 16+)", re.compile(r"\.defersSystemGestures\s*\(")),
    (
        ".persistentSystemOverlays (iOS 16+)",
        re.compile(r"\.persistentSystemOverlays\s*\("),
    ),
    ("@Observable macro (iOS 17+)", re.compile(r"@Observable\b")),
    ("Regex literal / Swift RegexBuilder (iOS 16+)", re.compile(r"\bimport\s+RegexBuilder\b")),
    ("import Charts (iOS 16+)", re.compile(r"\bimport\s+Charts\b")),
]

# Patterns for accidentally committed credentials/secrets
SECRET_PATTERNS: List[Tuple[str, re.Pattern[str]]] = [
    (
        "Google OAuth Client ID",
        re.compile(r"\b[0-9]{9,}-[A-Za-z0-9_-]{16,}\.apps\.googleusercontent\.com\b"),
    ),
    ("Google API Key", re.compile(r"\bAIza[0-9A-Za-z_-]{35}\b")),
    ("Google OAuth Access Token", re.compile(r"\bya29\.[0-9A-Za-z._-]{20,}\b")),
    ("Google OAuth Refresh Token", re.compile(r"\b1//[0-9A-Za-z_-]{20,}\b")),
    ("Private Key PEM Header", re.compile(r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----")),
]

SKIP_SECRET_DIRS = {".git", "build", "DerivedData", "Generated", "__pycache__"}
SKIP_SECRET_SUFFIXES = {".png", ".jpg", ".jpeg", ".gif", ".ico", ".ipa", ".zip", ".pdf", ".mp4", ".mkv"}


def strip_swift_comments_and_strings(code: str) -> List[str]:
    """Return lines with Swift comments and string literal contents blanked out,
    preserving line count and braces outside comments/strings."""
    result_chars: List[str] = []
    i = 0
    n = len(code)
    block_comment_depth = 0
    in_line_comment = False
    in_string = False
    in_multiline_string = False

    while i < n:
        ch = code[i]
        nxt = code[i + 1] if i + 1 < n else ""

        if in_line_comment:
            if ch == "\n":
                in_line_comment = False
                result_chars.append("\n")
            else:
                result_chars.append(" ")
            i += 1
            continue

        if block_comment_depth > 0:
            if ch == "/" and nxt == "*":
                block_comment_depth += 1
                result_chars.extend([" ", " "])
                i += 2
            elif ch == "*" and nxt == "/":
                block_comment_depth -= 1
                result_chars.extend([" ", " "])
                i += 2
            elif ch == "\n":
                result_chars.append("\n")
                i += 1
            else:
                result_chars.append(" ")
                i += 1
            continue

        if in_multiline_string:
            if code[i : i + 3] == '"""':
                in_multiline_string = False
                result_chars.extend([" ", " ", " "])
                i += 3
            elif ch == "\n":
                result_chars.append("\n")
                i += 1
            else:
                result_chars.append(" ")
                i += 1
            continue

        if in_string:
            if ch == "\\" and i + 1 < n:
                result_chars.extend([" ", " "])
                i += 2
            elif ch == '"':
                in_string = False
                result_chars.append(" ")
                i += 1
            elif ch == "\n":
                in_string = False
                result_chars.append("\n")
                i += 1
            else:
                result_chars.append(" ")
                i += 1
            continue

        # Normal code state
        if ch == "/" and nxt == "/":
            in_line_comment = True
            result_chars.extend([" ", " "])
            i += 2
        elif ch == "/" and nxt == "*":
            block_comment_depth = 1
            result_chars.extend([" ", " "])
            i += 2
        elif code[i : i + 3] == '"""':
            in_multiline_string = True
            result_chars.extend([" ", " ", " "])
            i += 3
        elif ch == '"':
            in_string = True
            result_chars.append(" ")
            i += 1
        else:
            result_chars.append(ch)
            i += 1

    return "".join(result_chars).splitlines()


def check_structure(errors: List[str]) -> None:
    required_files = [
        REPO_ROOT / ".gitignore",
        PROJECT_YML,
        ENTITLEMENTS_PLIST,
        WORKFLOW_YML,
        SOURCES_DIR / "App" / "AppDelegate.swift",
        SOURCES_DIR / "App" / "SceneDelegate.swift",
        SOURCES_DIR / "App" / "OrientationLockManager.swift",
    ]
    for path in required_files:
        if not path.is_file():
            errors.append(f"Missing required file: {path.relative_to(REPO_ROOT)}")

    if not ENGINE_DIR.is_dir() or not list(ENGINE_DIR.glob("*.swift")):
        errors.append("Sources/Engine/ must contain at least one Swift file.")


def check_project_yml(errors: List[str]) -> None:
    if not PROJECT_YML.is_file():
        return

    raw = PROJECT_YML.read_text(encoding="utf-8")
    # Remove inline YAML comments for validation while preserving line structure
    lines = [re.sub(r"#.*$", "", line).rstrip() for line in raw.splitlines()]
    cleaned = "\n".join(lines)

    # Disallow entitlements: block in project.yml (entitlements must be applied via ldid)
    if re.search(r"^\s*entitlements\s*:", cleaned, re.MULTILINE):
        errors.append("project.yml must NOT contain an 'entitlements:' block (use ldid in CI).")

    # Required settings checks
    required_patterns = [
        (r'SWIFT_VERSION\s*:\s*["\']?5\.0["\']?', 'SWIFT_VERSION must be "5.0"'),
        (r'ARCHS\s*:\s*["\']?arm64["\']?', 'ARCHS must be "arm64"'),
        (r'IPHONEOS_DEPLOYMENT_TARGET\s*:\s*["\']?15\.0["\']?', 'IPHONEOS_DEPLOYMENT_TARGET must be "15.0"'),
        (r'deploymentTarget\s*:\s*["\']?15\.0["\']?', 'Target deploymentTarget must be "15.0"'),
        (
            rf"PRODUCT_BUNDLE_IDENTIFIER\s*:\s*{re.escape(EXPECTED_BUNDLE_ID)}\b",
            f"PRODUCT_BUNDLE_IDENTIFIER must be {EXPECTED_BUNDLE_ID}",
        ),
        (r"CODE_SIGNING_ALLOWED\s*:\s*NO\b", "CODE_SIGNING_ALLOWED must be NO"),
        (r"CODE_SIGNING_REQUIRED\s*:\s*NO\b", "CODE_SIGNING_REQUIRED must be NO"),
        (r"UISceneDelegateClassName\s*:\s*\$\(PRODUCT_MODULE_NAME\)\.SceneDelegate\b", "SceneDelegate must be registered in UIApplicationSceneManifest"),
    ]
    for pattern, msg in required_patterns:
        if not re.search(pattern, cleaned):
            errors.append(f"project.yml check failed: {msg}")

    # MPVKit dependency checks
    if "MPVKit-GPL" in cleaned:
        errors.append("project.yml must use LGPL product 'MPVKit', NOT 'MPVKit-GPL'.")
    if not re.search(r"url\s*:\s*https://github\.com/mpvkit/MPVKit\.git\b", cleaned):
        errors.append("project.yml must reference https://github.com/mpvkit/MPVKit.git.")
    if not re.search(r"product\s*:\s*MPVKit\b", cleaned):
        errors.append("project.yml must depend on product 'MPVKit'.")

    exact_match = re.search(r'exactVersion\s*:\s*["\']([^"\']+)["\']', cleaned)
    if not exact_match:
        errors.append("project.yml must pin MPVKit with 'exactVersion'.")
    else:
        ver = exact_match.group(1).strip()
        if not ver or ver == "VERIFIED_RELEASE_TAG" or "TODO" in ver.upper():
            errors.append(f"project.yml MPVKit exactVersion is not a real release tag: {ver!r}")


def check_entitlements(errors: List[str]) -> None:
    if not ENTITLEMENTS_PLIST.is_file():
        return

    try:
        with ENTITLEMENTS_PLIST.open("rb") as f:
            data = plistlib.load(f)
    except Exception as exc:
        errors.append(f"Signing/DriveStream.entitlements is not a valid plist: {exc}")
        return

    if not isinstance(data, dict):
        errors.append("Signing/DriveStream.entitlements root must be a <dict>.")
        return

    if data.get("application-identifier") != EXPECTED_APP_ID:
        errors.append(
            f"Entitlements 'application-identifier' must be {EXPECTED_APP_ID!r}, got {data.get('application-identifier')!r}"
        )
    if data.get("com.apple.developer.team-identifier") != EXPECTED_TEAM_ID:
        errors.append(
            f"Entitlements 'com.apple.developer.team-identifier' must be {EXPECTED_TEAM_ID!r}, got {data.get('com.apple.developer.team-identifier')!r}"
        )
    groups = data.get("keychain-access-groups")
    if not isinstance(groups, list) or EXPECTED_APP_ID not in groups:
        errors.append(
            f"Entitlements 'keychain-access-groups' must include {EXPECTED_APP_ID!r}, got {groups!r}"
        )


def check_swift_sources(errors: List[str]) -> None:
    if not SOURCES_DIR.is_dir():
        errors.append("Sources/ directory is missing.")
        return

    swift_files = sorted(SOURCES_DIR.rglob("*.swift"))
    if not swift_files:
        errors.append("No Swift source files found under Sources/.")
        return

    libmpv_import_re = re.compile(r"^\s*(?:@\w+\s+)*import\s+Libmpv\b")
    swiftui_app_re = re.compile(r"\bstruct\s+\w+\s*:\s*App\b")
    available_if_re = re.compile(r"\bif\b.*#available\s*\(\s*iOS\s+(?:1[6-9]|[2-9][0-9])")
    available_guard_re = re.compile(r"\bguard\b.*#available\s*\(\s*iOS\s+(?:1[6-9]|[2-9][0-9])")
    available_attr_re = re.compile(r"@available\s*\(\s*iOS\s+(?:1[6-9]|[2-9][0-9])")

    for swift_file in swift_files:
        rel_path = swift_file.relative_to(REPO_ROOT)
        in_engine = ENGINE_DIR in swift_file.parents
        raw = swift_file.read_text(encoding="utf-8")
        cleaned_lines = strip_swift_comments_and_strings(raw)

        # Track brace depth for #available / @available guards
        brace_depth = 0
        # Stack of (enter_depth, is_else_branch_pending) for guarded scopes
        guarded_depths: List[int] = []
        pending_guard_brace = False
        pending_attr_guard = False

        for line_no, line in enumerate(cleaned_lines, start=1):
            # 1. Check forbidden `import Libmpv` outside Sources/Engine/
            if libmpv_import_re.search(line) and not in_engine:
                errors.append(
                    f"{rel_path}:{line_no}: 'import Libmpv' is forbidden outside Sources/Engine/"
                )

            # 2. Disallow SwiftUI App lifecycle replacing UIKit AppDelegate
            if swiftui_app_re.search(line):
                errors.append(
                    f"{rel_path}:{line_no}: SwiftUI App lifecycle is disallowed; use UIKit AppDelegate + SceneDelegate."
                )

            # 3. Track availability scopes
            if available_attr_re.search(line):
                pending_attr_guard = True

            if available_if_re.search(line):
                pending_guard_brace = True

            if available_guard_re.search(line):
                # `guard #available(iOS 16, *) else { return }` protects the enclosing scope after else
                guarded_depths.append(brace_depth)

            # Check whether this line is currently inside an iOS 16+ availability guard
            # Note: an `} else {` closes the guarded `if #available` branch
            stripped = line.strip()
            if stripped.startswith("}") and guarded_depths:
                # Close depths before checking line tokens if line starts with closing brace
                leading_closes = 0
                for ch in stripped:
                    if ch == "}":
                        leading_closes += 1
                    else:
                        break
                temp_depth = brace_depth - leading_closes
                while guarded_depths and guarded_depths[-1] > temp_depth:
                    guarded_depths.pop()

            is_guarded = bool(guarded_depths) or pending_attr_guard or pending_guard_brace

            if not is_guarded:
                for api_name, pattern in IOS16_PLUS_PATTERNS:
                    if pattern.search(line):
                        errors.append(
                            f"{rel_path}:{line_no}: iOS 16+ API '{api_name}' used outside #available(iOS 16.0, *) guard"
                        )

            # Update brace depth for subsequent lines
            for ch in line:
                if ch == "{":
                    brace_depth += 1
                    if pending_guard_brace:
                        guarded_depths.append(brace_depth)
                        pending_guard_brace = False
                    if pending_attr_guard:
                        guarded_depths.append(brace_depth)
                        pending_attr_guard = False
                elif ch == "}":
                    brace_depth = max(0, brace_depth - 1)
                    while guarded_depths and guarded_depths[-1] > brace_depth:
                        guarded_depths.pop()


def check_no_hardcoded_secrets(errors: List[str]) -> None:
    for root, dirs, files in os.walk(REPO_ROOT):
        dirs[:] = [d for d in dirs if d not in SKIP_SECRET_DIRS]
        root_path = Path(root)
        for filename in files:
            path = root_path / filename
            if path.suffix.lower() in SKIP_SECRET_SUFFIXES:
                continue
            if path == Path(__file__).resolve():
                continue
            try:
                content = path.read_text(encoding="utf-8")
            except UnicodeDecodeError:
                continue
            rel = path.relative_to(REPO_ROOT)
            for line_no, line in enumerate(content.splitlines(), start=1):
                for label, pattern in SECRET_PATTERNS:
                    if pattern.search(line):
                        errors.append(f"{rel}:{line_no}: Potential hardcoded secret ({label}) detected")


def main() -> int:
    errors: List[str] = []

    checks = [
        ("Repository structure", check_structure),
        ("project.yml configuration", check_project_yml),
        ("Signing/DriveStream.entitlements", check_entitlements),
        ("Swift sources (iOS 15.0 & Libmpv isolation)", check_swift_sources),
        ("Hardcoded secrets scan", check_no_hardcoded_secrets),
    ]

    print("Running DriveStream preflight checks...")
    for name, fn in checks:
        before = len(errors)
        fn(errors)
        added = len(errors) - before
        status = "PASS" if added == 0 else f"FAIL ({added} issue(s))"
        print(f"  [{status}] {name}")

    if errors:
        print("\nPreflight failed with the following errors:", file=sys.stderr)
        for err in errors:
            print(f"  - {err}", file=sys.stderr)
        return 1

    print("\nAll preflight checks passed (100%).")
    return 0


if __name__ == "__main__":
    sys.exit(main())
