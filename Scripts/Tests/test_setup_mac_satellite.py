from pathlib import Path
import re
import unittest


PROJECT = Path(__file__).parents[2]
SCRIPT = PROJECT / "Scripts" / "setup-mac-satellite.sh"
WORKFLOWS = [
    PROJECT / ".github" / "workflows" / "ci.yml",
    PROJECT / ".github" / "workflows" / "stable-macos-build.yml",
]


def value(pattern: str, path: Path) -> str:
    match = re.search(pattern, path.read_text(encoding="utf-8"), flags=re.MULTILINE)
    assert match is not None, f"{pattern} not found in {path.name}"
    return match.group(1)


class SetupMacSatelliteTests(unittest.TestCase):
    """A Mac satellite must generate the project with the XcodeGen CI uses, or
    the committed project it produces fails CI's drift check."""

    def test_the_satellite_installs_the_xcodegen_ci_pins(self) -> None:
        script = (
            value(r'^XCODEGEN_VERSION="([^"]+)"$', SCRIPT),
            value(r'^XCODEGEN_SHA256="([0-9a-f]{64})"$', SCRIPT),
        )
        for workflow in WORKFLOWS:
            pinned = (
                value(r"^\s+version='([^']+)'$", workflow),
                value(r"^\s+expected_sha='([0-9a-f]{64})'$", workflow),
            )
            self.assertEqual(script, pinned, workflow.name)


if __name__ == "__main__":
    unittest.main()
