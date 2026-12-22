"""Regenerate the shared project with the XcodeGen version pinned in CI."""
from pathlib import Path
import re
import subprocess

apple = Path(__file__).resolve().parents[1] / "Apple"
if subprocess.check_output(["xcodegen", "--version"], text=True).strip() != "Version: 2.49.1":
    raise SystemExit("Use XcodeGen 2.49.1 (see .github/workflows/ci.yml)")
subprocess.run(["xcodegen", "generate"], cwd=apple, check=True)

# XcodeGen leaves random TEMP_UUIDs on the unlinked SeafileCore products.
# Assign IDs by build-file order, not by the random order of the definitions.
project = apple / "SeafileProvider.xcodeproj/project.pbxproj"
text = project.read_text()
pattern = r'"TEMP_[0-9A-F-]+"'
blocks = re.findall(r'^\t\t' + pattern + r' /\* SeafileCore \*/ = \{.*?^\t\t\};\n', text, re.M | re.S)
refs = re.findall(r'productRef = (' + pattern + r') /\* SeafileCore \*/;', text)
if refs or blocks or "TEMP_" in text:
    if len(set(refs)) != len(blocks) or len(refs) != len(blocks):
        raise SystemExit("Unexpected temporary package references")
    ids = {ref: f"C0DE{index:020X}" for index, ref in enumerate(refs)}
    if any(value in text for value in ids.values()):
        raise SystemExit("Generated package ID collision")
    text = text.replace("".join(blocks), "".join(sorted(blocks, key=lambda b: ids[b.split()[0]])))
    text = re.sub(pattern, lambda match: ids[match.group()], text)

# XcodeGen names the local package folder after the checkout directory and
# derives its ID from that name. Normalize the navigator entry and reference.
folder = re.search(r'^\t\t([A-F0-9]{24}) /\* .*? \*/ = \{isa = PBXFileReference; '
                   r'lastKnownFileType = folder; name = .*?; path = \.\.; sourceTree = SOURCE_ROOT; \};$',
                   text, re.M)
if not folder:
    raise SystemExit("Missing local package folder")
start, rest = text.split("/* Begin PBXFileReference section */\n")
files, end = rest.split("/* End PBXFileReference section */")
files = files.replace(folder[0], "\t\tC0DEFFFFFFFFFFFFFFFFFFFF /* SeafileCore */ = {isa = PBXFileReference; "
                      "lastKnownFileType = folder; name = SeafileCore; path = ..; sourceTree = SOURCE_ROOT; };")
end = re.sub(folder[1] + r" /\* .*? \*/", "C0DEFFFFFFFFFFFFFFFFFFFF /* SeafileCore */", end)
project.write_text(start + "/* Begin PBXFileReference section */\n" +
                   "".join(sorted(files.splitlines(keepends=True))) + "/* End PBXFileReference section */" + end)
