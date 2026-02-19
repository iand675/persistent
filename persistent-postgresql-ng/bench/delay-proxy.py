#!/usr/bin/env python3
"""TCP proxy that adds artificial latency to every packet.

Usage: python3 delay-proxy.py <listen_port> <target_host> <target_port> <delay_ms>

Each direction (client→server and server→client) gets the delay added,
so the effective round-trip latency increase is 2 * delay_ms.
"""

import asyncio
import sys
import time


async def pipe(reader, writer, delay_sec, label):
    try:
        while True:
            data = await reader.read(65536)
            if not data:
                break
            if delay_sec > 0:
                await asyncio.sleep(delay_sec)
            writer.write(data)
            await writer.drain()
    except (ConnectionResetError, BrokenPipeError):
        pass
    finally:
        writer.close()


async def handle_client(client_reader, client_writer, target_host, target_port, delay_sec):
    try:
        server_reader, server_writer = await asyncio.open_connection(target_host, target_port)
    except Exception as e:
        print(f"Failed to connect to {target_host}:{target_port}: {e}")
        client_writer.close()
        return

    await asyncio.gather(
        pipe(client_reader, server_writer, delay_sec, "c→s"),
        pipe(server_reader, client_writer, delay_sec, "s→c"),
    )


async def main():
    if len(sys.argv) != 5:
        print(f"Usage: {sys.argv[0]} <listen_port> <target_host> <target_port> <delay_ms>")
        sys.exit(1)

    listen_port = int(sys.argv[1])
    target_host = sys.argv[2]
    target_port = int(sys.argv[3])
    delay_ms = float(sys.argv[4])
    delay_sec = delay_ms / 1000.0

    async def on_connect(reader, writer):
        await handle_client(reader, writer, target_host, target_port, delay_sec)

    server = await asyncio.start_server(on_connect, "127.0.0.1", listen_port)
    addr = server.sockets[0].getsockname()
    print(f"Delay proxy listening on {addr[0]}:{addr[1]}")
    print(f"Forwarding to {target_host}:{target_port} with {delay_ms}ms delay per direction")
    print(f"Effective RTT increase: {delay_ms * 2}ms")

    async with server:
        await server.serve_forever()


if __name__ == "__main__":
    asyncio.run(main())
