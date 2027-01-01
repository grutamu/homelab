"""python -m canary serve | snapshot | verify [--timeout N] [--baseline -]"""

import argparse
import logging
import sys

from . import runner, verify


def main(argv=None):
    parser = argparse.ArgumentParser(prog="canary")
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("serve", help="run the checks on a schedule and publish metrics")
    commands.add_parser("snapshot", help="test everything once and print the results as JSON")
    check = commands.add_parser("verify", help="test everything and exit 1 if something broke")
    check.add_argument("--timeout", type=int, default=180,
                       help="seconds to wait for apps that are still starting")
    check.add_argument("--baseline", choices=["-"], help="read a snapshot from stdin")
    args = parser.parse_args(argv)

    logging.basicConfig(level=logging.INFO, format="%(levelname)s %(message)s")
    if args.command == "serve":
        runner.serve()
    elif args.command == "snapshot":
        print(verify.snapshot())
    else:
        text, ok = verify.verify(sys.stdin.read() if args.baseline else "", args.timeout)
        print(text)
        return 0 if ok else 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
