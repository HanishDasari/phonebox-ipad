#!/usr/bin/env python3
"""
Applies phonebox-ipad's additions to a checkout of PhoneBox before the iOS app is built.

    python3 scripts/apply_patches.py <path to the phonebox checkout> <results.json>

Each addition is applied on its own and finds its place by a line of upstream code (an "anchor"), not by line
numbers. When upstream changes so that an anchor is gone, that addition is skipped and reported, and the others still
go in. Nothing is ever half-applied: a skipped addition leaves no files or edits behind.

Additions:
  icon       the PhoneBox app icon (skipped once upstream ships its own)
  extras     keep the screen awake + window.Android (brightness, battery, 12/24 h clock, haptics, dictation)
  stream     the live event stream (needs extras)
  dictation  the microphone and speech-recognition prompts dictation needs in Info.plist (needs extras)

Only the Python standard library is used.
"""
import json
import re
import shutil
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent.parent
PATCHES = HERE / "patches"


class Skip(Exception):
    """An addition that cannot go in; the message says why."""


class Edits:
    """Text edits collected first and written only when the whole addition fits."""

    def __init__(self):
        self.texts: dict[Path, str] = {}

    def read(self, path: Path) -> str:
        if path not in self.texts:
            if not path.is_file():
                raise Skip(f"{path.name} is missing")
            self.texts[path] = path.read_text(encoding="utf-8")
        return self.texts[path]

    def insert(self, path: Path, anchor: str, make, *, before: bool, what: str) -> None:
        """Inserts make(indent) before or after the first line matching the anchor regex."""
        text = self.read(path)
        m = re.search(anchor, text, re.MULTILINE)
        if not m:
            raise Skip(f"{path.name}: can't find {what}")
        line_start = text.rfind("\n", 0, m.start()) + 1
        line_end = text.find("\n", m.end())
        line_end = len(text) if line_end < 0 else line_end + 1
        indent = re.match(r"[ \t]*", text[line_start:]).group(0)
        block = make(indent)
        if not block.endswith("\n"):
            block += "\n"
        at = line_start if before else line_end
        self.texts[path] = text[:at] + block + text[at:]

    def contains(self, path: Path, needle: str) -> bool:
        return needle in self.read(path)

    def write(self) -> None:
        for path, text in self.texts.items():
            path.write_text(text, encoding="utf-8")


def main() -> None:
    root = Path(sys.argv[1]).resolve()
    results_path = Path(sys.argv[2])
    ios = root / "ios" / "PhoneBox"
    app = ios / "PhoneBox"
    project = ios / "project.yml"
    panel_view = app / "Panel" / "PanelView.swift"
    agent_client = app / "Networking" / "AgentClient.swift"
    results: dict[str, str] = {}

    def attempt(name: str, fn) -> bool:
        try:
            fn()
            results[name] = "applied"
            return True
        except Skip as e:
            results[name] = f"skipped: {e}"
            return False

    # ---------------------------------------------------------------- icon
    def icon():
        if list(app.rglob("AppIcon.appiconset")):
            raise Skip("upstream has its own app icon now")
        edits = Edits()
        if not edits.contains(project, "ASSETCATALOG_COMPILER_APPICON_NAME"):
            edits.insert(project, r"^[ \t]+PRODUCT_BUNDLE_IDENTIFIER:", lambda i: f"{i}ASSETCATALOG_COMPILER_APPICON_NAME: AppIcon",
                         before=False, what="the build settings (PRODUCT_BUNDLE_IDENTIFIER)")
        catalog = app / "Assets.xcassets"
        if not catalog.exists():
            catalog.mkdir()
            shutil.copy2(PATCHES / "app-icon" / "Contents.json", catalog / "Contents.json")
        shutil.copytree(PATCHES / "app-icon" / "AppIcon.appiconset", catalog / "AppIcon.appiconset")
        edits.write()

    attempt("icon", icon)

    # ---------------------------------------------------------------- stream accessor (checked first, used by extras)
    stream_edits = Edits()

    def stream_prepare():
        for needle, what in [
            ("private func identify(_ request: inout URLRequest, token: String)", "identify(_:token:)"),
            ("private var endpoints:", "endpoints"),
            ("private var invalidated", "invalidated"),
            ("private let lock = NSLock()", "lock"),
            ("private let computer: PairedComputer", "computer"),
        ]:
            if not stream_edits.contains(agent_client, needle):
                raise Skip(f"AgentClient.swift: {what} changed")
        stream_edits.insert(agent_client, r"^[ \t]*// MARK: - Another paired computer", stream_method,
                            before=True, what="the 'Another paired computer' section")

    stream_ok = attempt("stream", stream_prepare)

    # ---------------------------------------------------------------- extras (keep-awake + bridge), carries the stream
    def extras():
        edits = Edits()
        if not edits.contains(panel_view, "private let client: AgentClient"):
            raise Skip("PanelView.swift: the coordinator's client changed")
        source = "{ [weak client = self.client] in client?.ipadStreamRequests() }" if stream_ok else "nil"
        edits.insert(panel_view, r"^[ \t]*self\.webView = webView[ \t]*$",
                     lambda i: f"{i}IPadExtras.attach(to: webView, streamSource: {source}) // phonebox-ipad",
                     before=True, what="where the web view is stored (self.webView = webView)")
        edits.insert(panel_view, r"^[ \t]*func shutdown\(\) \{[ \t]*$",
                     lambda i: f"{i}    if let webView {{ IPadExtras.detach(from: webView) }} // phonebox-ipad",
                     before=False, what="shutdown()")
        (app / "Extras").mkdir(exist_ok=True)
        shutil.copy2(PATCHES / "ipad-extras" / "IPadExtras.swift", app / "Extras" / "IPadExtras.swift")
        edits.write()

    extras_ok = attempt("extras", extras)
    if stream_ok:
        if extras_ok:
            stream_edits.write()
        else:
            results["stream"] = "skipped: needs extras"

    # ---------------------------------------------------------------- dictation's Info.plist prompts
    def dictation():
        if not extras_ok:
            raise Skip("needs extras")
        edits = Edits()
        if edits.contains(project, "NSMicrophoneUsageDescription") and edits.contains(project, "NSSpeechRecognitionUsageDescription"):
            return
        edits.insert(project, r"^[ \t]+NSLocalNetworkUsageDescription:", lambda i: (
            f"{i}NSMicrophoneUsageDescription: PhoneBox uses the microphone only while the Dictation widget is listening, "
            f"to type what you say on your computer.\n"
            f"{i}NSSpeechRecognitionUsageDescription: PhoneBox turns what you say into text for the Dictation widget."),
            before=False, what="the Info.plist properties (NSLocalNetworkUsageDescription)")
        edits.write()

    attempt("dictation", dictation)

    results_path.write_text(json.dumps(results, indent=2) + "\n", encoding="utf-8")
    for name, state in results.items():
        print(f"{name:10} {state}")


def stream_method(indent: str) -> str:
    i = indent
    return "\n".join([
        f"{i}/// Added by phonebox-ipad: the live stream's requests (USB relay first, then the paired addresses) and the",
        f"{i}/// certificate pin. Nil once this client is invalidated.",
        f"{i}func ipadStreamRequests() -> (pin: String, requests: [URLRequest])? {{",
        f"{i}    lock.lock()",
        f"{i}    let dead = invalidated",
        f"{i}    lock.unlock()",
        f"{i}    if dead {{ return nil }}",
        f"{i}    let requests = endpoints.compactMap {{ endpoint -> URLRequest? in",
        f"{i}        guard let url = URL(string: \"https://\\(endpoint.host):\\(endpoint.port)/api/stream\") else {{ return nil }}",
        f"{i}        var request = URLRequest(url: url)",
        f"{i}        request.timeoutInterval = 8",
        f"{i}        identify(&request, token: computer.token)",
        f"{i}        return request",
        f"{i}    }}",
        f"{i}    return (pin: computer.fingerprint, requests: requests)",
        f"{i}}}",
        "",
        "",
    ])


if __name__ == "__main__":
    main()
