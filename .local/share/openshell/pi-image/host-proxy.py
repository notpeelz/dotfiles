#!/usr/bin/env python3

import asyncio

import aiohttp
from aiohttp import web

# Sandbox-facing port -> upstream base URL on the LAN.
ROUTES = {
    8787: "https://litellm.crank.peelzfreak.com",  # LiteLLM, provider litellm
    8788: "https://mcp.search.peelzfreak.com",  # SearXNG MCP, provider searxng-mcp
}
LISTEN_HOST = "127.0.0.1"
TIMEOUT = aiohttp.ClientTimeout(total=None, connect=15, sock_read=600)
HOP_BY_HOP = {
    "connection",
    "keep-alive",
    "proxy-authenticate",
    "proxy-authorization",
    "te",
    "trailers",
    "transfer-encoding",
    "upgrade",
    "host",
    "content-length",
}


def make_handler(upstream: str):
    async def handle(request: web.Request) -> web.StreamResponse:
        url = upstream + request.path_qs
        headers = {
            key: value
            for key, value in request.headers.items()
            if key.lower() not in HOP_BY_HOP
        }
        body = await request.read()

        async with aiohttp.ClientSession(
            timeout=TIMEOUT, auto_decompress=False
        ) as session:
            async with session.request(
                request.method, url, headers=headers, data=body or None
            ) as response:
                response_headers = [
                    (key, value)
                    for key, value in response.headers.items()
                    if key.lower() not in HOP_BY_HOP
                ]
                stream = web.StreamResponse(
                    status=response.status, headers=response_headers
                )
                await stream.prepare(request)
                async for chunk in response.content.iter_any():
                    await stream.write(chunk)
                await stream.write_eof()
                return stream

    return handle


def make_app(upstream: str) -> web.Application:
    app = web.Application(client_max_size=0)
    app.router.add_route("*", "/{tail:.*}", make_handler(upstream))
    return app


async def main() -> None:
    runners = []
    for port, upstream in ROUTES.items():
        runner = web.AppRunner(make_app(upstream), access_log=None)
        await runner.setup()
        await web.TCPSite(runner, LISTEN_HOST, port).start()
        runners.append(runner)
    await asyncio.Event().wait()


if __name__ == "__main__":
    asyncio.run(main())
