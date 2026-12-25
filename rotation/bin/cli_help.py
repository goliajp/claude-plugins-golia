"""--help for the Python files of this directory that can be run; the shell ones have help.sh."""
import os
import sys


def show_help(doc):
    """prints doc and exits 0 when -h or --help stands before a `--`; else the number of last arguments that came after
    a `--` that is no longer among them (HARDEV_LITERAL_ARGS, see help.sh)"""
    text = int(os.environ.pop("HARDEV_LITERAL_ARGS", "0"))
    argv = sys.argv[1:len(sys.argv) - text]
    if {"-h", "--help"} & set(argv[:argv.index("--")] if "--" in argv else argv):
        print(doc.strip())
        sys.exit(0)
    return text
