"""--help for the Python files of this directory that can be run; the shell ones have help.sh."""
import sys


def show_help(doc):
    """prints doc and exits 0 when -h or --help stands before a `--`"""
    argv = sys.argv[1:]
    if {"-h", "--help"} & set(argv[:argv.index("--")] if "--" in argv else argv):
        print(doc.strip())
        sys.exit(0)
