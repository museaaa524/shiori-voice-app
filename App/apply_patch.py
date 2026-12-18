#!/usr/bin/env python3
"""Apply Phase-2 chat additions to a fresh upstream clone (v0.3.1).

Usage: apply_patch.py <Examples/IrodoriV5Trial dir> <project.pbxproj path>
Copies patched/new Swift files from this script's directory and registers the
two new files in the Xcode project. Fails loudly if anchors move.
"""
import shutil
import sys
from pathlib import Path

here = Path(__file__).resolve().parent
trial_dir = Path(sys.argv[1])
pbx = Path(sys.argv[2])

for name in ["TrialView.swift", "TrialViewModel.swift", "ChatView.swift", "RelayClient.swift"]:
    shutil.copyfile(here / name, trial_dir / name)
    print("copied", name)

# kb19: Smart Turn CoreML model (downloaded by CI into App/smart_turn.mlmodelc).
model_src = here / "smart_turn.mlmodelc"
assert model_src.is_dir(), "smart_turn.mlmodelc missing (CI download step)"
shutil.copytree(model_src, trial_dir / "smart_turn.mlmodelc", dirs_exist_ok=True)
print("copied smart_turn.mlmodelc")

# kb22: Haas ASR (vendored HaasCoreML sources + manager).
shutil.copyfile(here / "HaasASR.swift", trial_dir / "HaasASR.swift")
haas_files = sorted(p.name for p in (here / "HaasCoreML").glob("*.swift"))
assert len(haas_files) == 15, f"HaasCoreML sources: {haas_files}"
(trial_dir / "HaasCoreML").mkdir(exist_ok=True)
for name in haas_files:
    shutil.copyfile(here / "HaasCoreML" / name, trial_dir / "HaasCoreML" / name)
print("copied HaasASR.swift + HaasCoreML/", len(haas_files), "files")
# (ref id, build id, path) triples; ids 0100+/0200+ are unused upstream.
haas_entries = [("51858F570000000000000100", "51858F570000000000000200", "HaasASR.swift")]
for i, name in enumerate(haas_files):
    haas_entries.append((
        f"51858F570000000000000{101 + i:03d}",
        f"51858F570000000000000{201 + i:03d}",
        f"HaasCoreML/{name}",
    ))

s = pbx.read_text()

def must_replace(old, new):
    global s
    assert old in s, f"anchor not found: {old[:80]}"
    s = s.replace(old, new, 1)

# File references + build files for the two new sources.
must_replace(
    "\t\t51858F570000000000000027 = { isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = LicenseView.swift; sourceTree = \"<group>\"; };\n",
    "\t\t51858F570000000000000027 = { isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = LicenseView.swift; sourceTree = \"<group>\"; };\n"
    "\t\t51858F570000000000000028 = { isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = ChatView.swift; sourceTree = \"<group>\"; };\n"
    "\t\t51858F570000000000000029 = { isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = RelayClient.swift; sourceTree = \"<group>\"; };\n",
)
must_replace(
    "\t\t51858F570000000000000047 = { isa = PBXBuildFile; fileRef = 51858F570000000000000027; };\n",
    "\t\t51858F570000000000000047 = { isa = PBXBuildFile; fileRef = 51858F570000000000000027; };\n"
    "\t\t51858F570000000000000048 = { isa = PBXBuildFile; fileRef = 51858F570000000000000028; };\n"
    "\t\t51858F570000000000000049 = { isa = PBXBuildFile; fileRef = 51858F570000000000000029; };\n"
    "\t\t51858F570000000000000081 = { isa = PBXBuildFile; fileRef = 51858F570000000000000080; };\n",
)
must_replace(
    "\t\t51858F570000000000000029 = { isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = RelayClient.swift; sourceTree = \"<group>\"; };\n",
    "\t\t51858F570000000000000029 = { isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = RelayClient.swift; sourceTree = \"<group>\"; };\n"
    "\t\t51858F570000000000000080 = { isa = PBXFileReference; lastKnownFileType = wrapper.mlmodelc; path = smart_turn.mlmodelc; sourceTree = \"<group>\"; };\n",
)
# Group children.
must_replace(
    "51858F570000000000000026, 51858F570000000000000027,); path = IrodoriV5Trial;",
    "51858F570000000000000026, 51858F570000000000000027, 51858F570000000000000028, 51858F570000000000000029, 51858F570000000000000080,); path = IrodoriV5Trial;",
)
# Sources build phase.
must_replace(
    "51858F570000000000000045, 51858F570000000000000047,); runOnlyForDeploymentPostprocessing = 0; };\n\t\t51858F570000000000000007",
    "51858F570000000000000045, 51858F570000000000000047, 51858F570000000000000048, 51858F570000000000000049,); runOnlyForDeploymentPostprocessing = 0; };\n\t\t51858F570000000000000007",
)

must_replace(
    "files = (51858F570000000000000046, 51858F570000000000000060, 51858F570000000000000061, 51858F570000000000000062, 51858F570000000000000063,);",
    "files = (51858F570000000000000046, 51858F570000000000000081, 51858F570000000000000060, 51858F570000000000000061, 51858F570000000000000062, 51858F570000000000000063,);",
)

# kb22: register Haas sources (refs after the smart_turn ref, build files
# after its build file, group children + Sources phase appended).
haas_refs = "".join(
    f'\t\t{ref} = {{ isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = "{path}"; sourceTree = "<group>"; }};\n'
    for ref, _, path in haas_entries
)
must_replace(
    "\t\t51858F570000000000000080 = { isa = PBXFileReference; lastKnownFileType = wrapper.mlmodelc; path = smart_turn.mlmodelc; sourceTree = \"<group>\"; };\n",
    "\t\t51858F570000000000000080 = { isa = PBXFileReference; lastKnownFileType = wrapper.mlmodelc; path = smart_turn.mlmodelc; sourceTree = \"<group>\"; };\n"
    + haas_refs,
)
haas_builds = "".join(
    f"\t\t{build} = {{ isa = PBXBuildFile; fileRef = {ref}; }};\n"
    for ref, build, _ in haas_entries
)
must_replace(
    "\t\t51858F570000000000000081 = { isa = PBXBuildFile; fileRef = 51858F570000000000000080; };\n",
    "\t\t51858F570000000000000081 = { isa = PBXBuildFile; fileRef = 51858F570000000000000080; };\n"
    + haas_builds,
)
must_replace(
    "51858F570000000000000029, 51858F570000000000000080,); path = IrodoriV5Trial;",
    "51858F570000000000000029, 51858F570000000000000080, "
    + ", ".join(ref for ref, _, _ in haas_entries)
    + ",); path = IrodoriV5Trial;",
)
must_replace(
    "51858F570000000000000048, 51858F570000000000000049,); runOnlyForDeploymentPostprocessing = 0; };",
    "51858F570000000000000048, 51858F570000000000000049, "
    + ", ".join(build for _, build, _ in haas_entries)
    + ",); runOnlyForDeploymentPostprocessing = 0; };",
)

pbx.write_text(s)
print("pbxproj patched")

# Call mode needs mic + speech-recognition usage descriptions.
for plist in trial_dir.rglob("*.plist"):
    text = plist.read_text()
    if "NSMicrophoneUsageDescription" in text:
        continue
    if "</dict>" not in text:
        continue
    addition = (
        "\t<key>NSMicrophoneUsageDescription</key>\n"
        "\t<string>詩織との通話であなたの声を聞くためにマイクを使います</string>\n"
        "\t<key>NSSpeechRecognitionUsageDescription</key>\n"
        "\t<string>通話の声を文字に変えるために音声認識を使います</string>\n"
    )
    plist.write_text(text.replace("</dict>", addition + "</dict>", 1))
    print("plist keys added:", plist)
