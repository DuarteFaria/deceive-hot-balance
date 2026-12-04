"""dihotbalance serve | dihotbalance <command> [key=value ...]"""

import argparse
import json
import sys

from .bridge import Bridge, ModError, find_mod_dir
from .server import make_server


def parse_value(text: str):
    try:
        return json.loads(text)
    except json.JSONDecodeError:
        return text


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="dihotbalance", description="Change Deceive Inc. balance mid-match.")
    parser.add_argument("--server", help="Briefcase server id or folder (default: the only server with the mod)")
    parser.add_argument("command", help="serve, profiles, or a mod command such as status, players, effect")
    parser.add_argument("args", nargs="*", help="key=value arguments; values are parsed as JSON when they can be")
    parser.add_argument("--host", default="127.0.0.1", help="serve: address to listen on")
    parser.add_argument("--port", type=int, default=8791, help="serve: port to listen on (8790 is the panel in the game server)")
    parser.add_argument("--token", help="serve: require 'Authorization: Bearer <token>'")
    options = parser.parse_args(argv)

    try:
        bridge = Bridge(find_mod_dir(options.server))
        if options.command == "serve":
            server = make_server(bridge, options.host, options.port, options.token)
            print(f"dihotbalance API on http://{options.host}:{options.port}/v1/ for {bridge.mod_dir}")
            server.serve_forever()
        if options.command == "profiles":
            result = bridge.profiles()
        else:
            args = dict(arg.split("=", 1) for arg in options.args)
            result = bridge.call(options.command, **{key: parse_value(value) for key, value in args.items()})
    except (ModError, ValueError) as error:
        print(f"error: {error}", file=sys.stderr)
        return 1
    sys.stdout.reconfigure(encoding="utf-8")  # player names can hold any character
    print(json.dumps(result, indent=2, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
