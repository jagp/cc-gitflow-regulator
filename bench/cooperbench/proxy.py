"""The only way out of the agent's network: a CONNECT proxy for one host.

The answers to these tasks are public, so the agent must not reach a code host.
"""
import asyncio, sys

ALLOWED = sys.argv[1]  # host:port


async def pump(reader, writer):
    try:
        while data := await reader.read(65536):
            writer.write(data)
            await writer.drain()
    except OSError:
        pass
    finally:
        writer.close()


async def serve(reader, writer):
    request = (await reader.readuntil(b"\r\n\r\n")).decode("latin-1").split()
    if request[0] != "CONNECT" or request[1] != ALLOWED:
        print("refused", request[0], request[1], flush=True)
        writer.write(b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n")
        await writer.drain()
        return writer.close()
    host, port = ALLOWED.rsplit(":", 1)
    up_reader, up_writer = await asyncio.open_connection(host, int(port))
    writer.write(b"HTTP/1.1 200 OK\r\n\r\n")
    await asyncio.gather(pump(reader, up_writer), pump(up_reader, writer))


async def main():
    async with await asyncio.start_server(serve, "0.0.0.0", 3128) as server:
        await server.serve_forever()


asyncio.run(main())
