#!/usr/bin/env python3
"""Passes every connection to <listen address:port> on to <target address:port>, until it is stopped.

Usage: python3 -I scripts/ci/host-e2e/forward.py 172.17.0.1:5001 127.0.0.1:5001
"""

import asyncio
import sys


def parse_address(text):
    host, port = text.rsplit(":", 1)
    return host, int(port)


async def copy(reader, writer):
    try:
        while data := await reader.read(65536):
            writer.write(data)
            await writer.drain()
    except ConnectionError:
        pass
    finally:
        writer.close()


async def main(listen, target):
    async def forward(reader, writer):
        try:
            target_reader, target_writer = await asyncio.open_connection(*target)
        except OSError:
            writer.close()
            return
        await asyncio.gather(copy(reader, target_writer), copy(target_reader, writer))

    async with await asyncio.start_server(forward, *listen) as server:
        await server.serve_forever()


if __name__ == "__main__":
    asyncio.run(main(*map(parse_address, sys.argv[1:])))
