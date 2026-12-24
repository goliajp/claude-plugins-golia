"""The path of a step's plan file as it is recorded: with the name its directory holds, then relative to the project.

usage: plan_path.py <file> <project dir> <claude dir>   → two lines: the real path, the recorded path
"""

import os
import sys

given, project, config = sys.argv[1:]
directory, name = os.path.split(os.path.realpath(given))
entries = os.listdir(directory)
if name not in entries:
    name = next((entry for entry in entries if entry.casefold() == name.casefold()), name)
file = os.path.join(directory, name)
print(file)
bundles = os.path.realpath(os.path.join(config, "bundles"))
if os.path.commonpath((file, bundles)) == bundles:
    print(os.path.join(".claude", "bundles", os.path.relpath(file, bundles)))
else:
    print(os.path.relpath(file, os.path.realpath(project)))
