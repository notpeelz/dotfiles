#!/usr/bin/env python3

import asyncio
import json
import shutil
import time
import uuid

import aiohttp
from aiohttp import web

# Sandbox-facing port -> upstream base URL on the LAN.
ROUTES = {
    8787: "https://litellm.crank.peelzfreak.com",  # LiteLLM, provider litellm
    8788: "https://mcp.search.peelzfreak.com",  # SearXNG MCP, provider searxng-mcp
}
LISTEN_HOST = "127.0.0.1"
# Reserved path on the SearXNG port: the sandbox-side systemd-inhibit shim
# creates an inhibitor here, keeps it alive with heartbeats, and releases it
# explicitly or by letting the heartbeat expire.
INHIBIT_PATH = "/__pi_inhibit"
# Port whose app also serves INHIBIT_PATH (allowed by the searxng-mcp provider).
INHIBIT_PORT = 8788
INHIBIT_HEARTBEAT_TIMEOUT = 15.0
HOST_INHIBIT = shutil.which("systemd-inhibit")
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

# key -> (systemd-inhibit process, last heartbeat monotonic time)
INHIBITORS: dict[str, tuple[asyncio.subprocess.Process, float]] = {}


async def stop_inhibitor(key: str) -> None:
    entry = INHIBITORS.pop(key, None)
    if entry is None:
        return
    proc, _ = entry
    if proc.returncode is None:
        proc.terminate()
        try:
            await asyncio.wait_for(proc.wait(), timeout=5)
        except asyncio.TimeoutError:
            proc.kill()
            await proc.wait()


async def sweep_inhibitors() -> None:
    while True:
        await asyncio.sleep(5)
        now = time.monotonic()
        for key, (proc, last_seen) in list(INHIBITORS.items()):
            if proc.returncode is not None:
                INHIBITORS.pop(key, None)
            elif now - last_seen > INHIBIT_HEARTBEAT_TIMEOUT:
                await stop_inhibitor(key)


async def inhibit_start(request: web.Request) -> web.Response:
    if HOST_INHIBIT is None:
        return web.Response(status=503, text="systemd-inhibit not available on host\n")
    try:
        payload = await request.json()
    except (json.JSONDecodeError, UnicodeDecodeError):
        return web.Response(status=400, text="invalid JSON\n")
    what = str(payload.get("what", "sleep"))
    who = str(payload.get("who", "openshell-sandbox"))
    why = str(payload.get("why", "Pi agent is running"))
    mode = str(payload.get("mode", "block"))
    if mode not in {"block", "delay"}:
        return web.Response(status=400, text="invalid mode\n")

    proc = await asyncio.create_subprocess_exec(
        HOST_INHIBIT,
        f"--what={what}",
        f"--who={who}",
        f"--why={why}",
        f"--mode={mode}",
        "sleep",
        "infinity",
        stdout=asyncio.subprocess.DEVNULL,
        stderr=asyncio.subprocess.DEVNULL,
    )
    await asyncio.sleep(0.3)
    if proc.returncode is not None:
        return web.Response(status=500, text="systemd-inhibit failed to start\n")

    key = uuid.uuid4().hex
    INHIBITORS[key] = (proc, time.monotonic())
    return web.json_response({"id": key})


async def inhibit_heartbeat(request: web.Request) -> web.Response:
    key = request.match_info["id"]
    entry = INHIBITORS.get(key)
    if entry is None:
        return web.Response(status=404, text="unknown inhibitor\n")
    proc, _ = entry
    if proc.returncode is not None:
        INHIBITORS.pop(key, None)
        return web.Response(status=404, text="inhibitor exited\n")
    INHIBITORS[key] = (proc, time.monotonic())
    return web.Response(status=204)


async def inhibit_release(request: web.Request) -> web.Response:
    key = request.match_info["id"]
    if key not in INHIBITORS:
        return web.Response(status=404, text="unknown inhibitor\n")
    await stop_inhibitor(key)
    return web.Response(status=204)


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


def make_app(upstream: str, with_inhibit: bool = False) -> web.Application:
    app = web.Application(client_max_size=0)
    if with_inhibit:
        app.router.add_post(INHIBIT_PATH, inhibit_start)
        app.router.add_post(INHIBIT_PATH + "/{id}/heartbeat", inhibit_heartbeat)
        app.router.add_post(INHIBIT_PATH + "/{id}/release", inhibit_release)
    app.router.add_route("*", "/{tail:.*}", make_handler(upstream))
    return app


async def main() -> None:
    runners = []
    sweeper = asyncio.create_task(sweep_inhibitors())
    for port, upstream in ROUTES.items():
        app = make_app(upstream, with_inhibit=(port == INHIBIT_PORT))
        runner = web.AppRunner(app, access_log=None)
        await runner.setup()
        await web.TCPSite(runner, LISTEN_HOST, port).start()
        runners.append(runner)
    try:
        await asyncio.Event().wait()
    finally:
        sweeper.cancel()
        for key in list(INHIBITORS):
            await stop_inhibitor(key)
        for runner in runners:
            await runner.cleanup()


if __name__ == "__main__":
    asyncio.run(main())
