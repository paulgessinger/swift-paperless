"""Tests for delayed_proxy.py against a local upstream on ephemeral ports."""

import asyncio
import re
import time
from collections.abc import Awaitable, Callable

import aiohttp
import aiohttp.web
from aiohttp.test_utils import TestServer
from typer.testing import CliRunner
import typer

import delayed_proxy

DELAY = 0.2


def upstream_app(seen: list[dict]) -> aiohttp.web.Application:
    async def echo(request: aiohttp.web.Request) -> aiohttp.web.Response:
        body = await request.read()
        seen.append(
            {
                "method": request.method,
                "path": str(request.rel_url),
                "headers": dict(request.headers),
                "body": body,
            }
        )
        return aiohttp.web.Response(
            status=201 if request.method == "POST" else 200,
            body=b"upstream:" + body,
            headers={"X-Upstream": "yes"},
        )

    async def redirect(request: aiohttp.web.Request) -> aiohttp.web.Response:
        raise aiohttp.web.HTTPFound("/elsewhere")

    app = aiohttp.web.Application()
    app.router.add_route("*", "/redirect", redirect)
    app.router.add_route("*", "/{tail:.*}", echo)
    return app


def with_proxy(
    test: Callable[[aiohttp.ClientSession, str, list[dict]], Awaitable[None]],
    delay: float = 0,
    match: str | None = None,
) -> None:
    async def main() -> None:
        seen: list[dict] = []
        async with TestServer(upstream_app(seen)) as upstream:
            proxy_app = delayed_proxy.make_app(
                str(upstream.make_url("/")),
                delay,
                re.compile(match) if match else None,
            )
            async with TestServer(proxy_app) as proxy:
                async with aiohttp.ClientSession() as session:
                    await test(session, str(proxy.make_url("")), seen)

    asyncio.run(main())


async def timed(session: aiohttp.ClientSession, url: str) -> float:
    start = time.monotonic()
    async with session.get(url) as response:
        assert response.status == 200
        await response.read()
    return time.monotonic() - start


def test_forwards_method_path_query_body_and_headers() -> None:
    async def test(session, proxy, seen):
        async with session.post(
            f"{proxy}/api/documents/?page=2",
            data=b"payload",
            headers={"Authorization": "Token abc", "Accept-Encoding": "gzip"},
        ) as response:
            assert response.status == 201
            assert await response.read() == b"upstream:payload"
            assert response.headers["X-Upstream"] == "yes"

        [request] = seen
        assert request["method"] == "POST"
        assert request["path"] == "/api/documents/?page=2"
        assert request["body"] == b"payload"
        assert request["headers"]["Authorization"] == "Token abc"
        # The proxy asks upstream for uncompressed bodies.
        assert request["headers"]["Accept-Encoding"] == "identity"

    with_proxy(test)


def test_passes_redirects_through() -> None:
    async def test(session, proxy, seen):
        async with session.get(f"{proxy}/redirect", allow_redirects=False) as response:
            assert response.status == 302
            assert response.headers["Location"] == "/elsewhere"
        assert seen == []

    with_proxy(test)


def test_delays_every_request() -> None:
    async def test(session, proxy, seen):
        assert await timed(session, f"{proxy}/api/") >= DELAY

    with_proxy(test, delay=DELAY)


def test_delays_only_matching_paths(capsys) -> None:
    async def test(session, proxy, seen):
        assert await timed(session, f"{proxy}/api/documents/1/thumb/") >= DELAY
        assert await timed(session, f"{proxy}/api/tags/") < DELAY

    with_proxy(test, delay=DELAY, match=r"/thumb/")
    out = capsys.readouterr().out
    assert "GET /api/documents/1/thumb/ -> 200 [delayed 0.2s]" in out
    assert "GET /api/tags/ -> 200 [no delay]" in out


def test_cli_starts_the_app_on_the_requested_port(monkeypatch) -> None:
    calls = []
    monkeypatch.setattr(
        delayed_proxy.aiohttp.web,
        "run_app",
        lambda app, port, print: calls.append((app, port)),
    )
    cli = typer.Typer()
    cli.command()(delayed_proxy.main)
    result = CliRunner().invoke(
        cli, ["-u", "http://upstream:9000", "-p", "9999", "-d", "0.5", "-m", "thumb"]
    )
    assert result.exit_code == 0, result.output
    [(app, port)] = calls
    assert port == 9999
    assert isinstance(app, aiohttp.web.Application)
    assert "listening on http://localhost:9999" in result.output
    assert "Proxying to http://upstream:9000 with 0.5s delay (matching 'thumb')" in (
        result.output
    )
