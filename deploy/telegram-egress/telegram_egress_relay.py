#!/usr/bin/env python3
"""Telegram-only TCP egress relay for Jenkins agents.

Agents resolve api.telegram.org to this container through a Docker network alias.
The relay accepts TCP/443 and forwards bytes to Telegram either through a checked
edge IP or through an optional authenticated SOCKS5 upstream. It is not a generic
proxy: the destination is fixed to api.telegram.org:443, so upstream credentials
never need to exist in job XML, workspaces, or student-controlled agent containers.
"""

from __future__ import annotations

import asyncio
import ipaddress
import logging
import os
import pwd
import signal
from dataclasses import dataclass

LOG = logging.getLogger("telegram-egress-relay")

TARGET_HOST = os.environ.get("TELEGRAM_TARGET_HOST", "api.telegram.org")
TARGET_PORT = int(os.environ.get("TELEGRAM_TARGET_PORT", "443"))
LISTEN_HOST = os.environ.get("TELEGRAM_RELAY_LISTEN_HOST", "0.0.0.0")
LISTEN_PORT = int(os.environ.get("TELEGRAM_RELAY_LISTEN_PORT", "443"))
HEALTH_HOST = os.environ.get("TELEGRAM_RELAY_HEALTH_HOST", "127.0.0.1")
HEALTH_PORT = int(os.environ.get("TELEGRAM_RELAY_HEALTH_PORT", "9443"))
CONNECT_TIMEOUT = float(os.environ.get("TELEGRAM_RELAY_CONNECT_TIMEOUT", "3"))
SESSION_TIMEOUT = float(os.environ.get("TELEGRAM_RELAY_SESSION_TIMEOUT", "90"))
EGRESS_MODE = os.environ.get("TELEGRAM_EGRESS_MODE", "auto").strip().lower()

DEFAULT_EDGE_IPS = "149.154.167.220,149.154.166.110"
EDGE_IPS = [
    ip.strip()
    for ip in os.environ.get("TELEGRAM_EDGE_IPS", DEFAULT_EDGE_IPS).split(",")
    if ip.strip()
]

SOCKS_HOST = os.environ.get("TELEGRAM_SOCKS_HOST", "").strip()
SOCKS_PORT = int(os.environ.get("TELEGRAM_SOCKS_PORT", "7777"))
SOCKS_USERNAME = os.environ.get("TELEGRAM_SOCKS_USERNAME", "")
SOCKS_PASSWORD = os.environ.get("TELEGRAM_SOCKS_PASSWORD", "")

_last_good_edge_ip: str | None = None


@dataclass(frozen=True)
class UpstreamTarget:
    host: str
    port: int


def _validate_config() -> None:
    if EGRESS_MODE not in {"auto", "direct", "socks"}:
        raise ValueError(f"unsupported TELEGRAM_EGRESS_MODE={EGRESS_MODE!r}")
    for value in EDGE_IPS:
        ipaddress.ip_address(value)
    if SOCKS_USERNAME and not SOCKS_PASSWORD:
        raise ValueError("TELEGRAM_SOCKS_PASSWORD is required when TELEGRAM_SOCKS_USERNAME is set")
    if len(SOCKS_USERNAME.encode()) > 255 or len(SOCKS_PASSWORD.encode()) > 255:
        raise ValueError("SOCKS username/password must fit one-byte length fields")


async def _read_exact(reader: asyncio.StreamReader, size: int) -> bytes:
    return await asyncio.wait_for(reader.readexactly(size), timeout=CONNECT_TIMEOUT)


async def _open_socks5(target: UpstreamTarget) -> tuple[asyncio.StreamReader, asyncio.StreamWriter]:
    if not SOCKS_HOST:
        raise RuntimeError("TELEGRAM_SOCKS_HOST is empty")

    reader, writer = await asyncio.wait_for(
        asyncio.open_connection(SOCKS_HOST, SOCKS_PORT), timeout=CONNECT_TIMEOUT
    )
    try:
        writer.write(b"\x05\x01\x02")
        await writer.drain()
        version, method = await _read_exact(reader, 2)
        if version != 0x05 or method != 0x02:
            raise RuntimeError(f"SOCKS5 upstream did not select username/password auth (method={method})")

        username = SOCKS_USERNAME.encode()
        password = SOCKS_PASSWORD.encode()
        writer.write(
            b"\x01"
            + bytes([len(username)])
            + username
            + bytes([len(password)])
            + password
        )
        await writer.drain()
        auth_version, status = await _read_exact(reader, 2)
        if auth_version != 0x01 or status != 0x00:
            raise RuntimeError("SOCKS5 authentication failed")

        host = target.host.encode("idna")
        if len(host) > 255:
            raise RuntimeError("target hostname is too long for SOCKS5")
        writer.write(
            b"\x05\x01\x00\x03"
            + bytes([len(host)])
            + host
            + target.port.to_bytes(2, "big")
        )
        await writer.drain()

        header = await _read_exact(reader, 4)
        if header[0] != 0x05 or header[1] != 0x00:
            raise RuntimeError(f"SOCKS5 connect failed (reply={header[1] if len(header) > 1 else 'short'})")
        atyp = header[3]
        if atyp == 0x01:
            await _read_exact(reader, 4)
        elif atyp == 0x03:
            length = (await _read_exact(reader, 1))[0]
            await _read_exact(reader, length)
        elif atyp == 0x04:
            await _read_exact(reader, 16)
        else:
            raise RuntimeError(f"SOCKS5 connect returned unknown address type {atyp}")
        await _read_exact(reader, 2)
        return reader, writer
    except Exception:
        writer.close()
        try:
            await writer.wait_closed()
        except Exception:
            pass
        raise


async def _open_direct(target: UpstreamTarget) -> tuple[asyncio.StreamReader, asyncio.StreamWriter]:
    global _last_good_edge_ip
    if not EDGE_IPS:
        raise RuntimeError("no TELEGRAM_EDGE_IPS configured")

    ordered = list(EDGE_IPS)
    if _last_good_edge_ip in ordered:
        ordered.remove(_last_good_edge_ip)  # type: ignore[arg-type]
        ordered.insert(0, _last_good_edge_ip)  # type: ignore[arg-type]

    errors: list[str] = []
    for edge_ip in ordered:
        try:
            reader, writer = await asyncio.wait_for(
                asyncio.open_connection(edge_ip, target.port), timeout=CONNECT_TIMEOUT
            )
            _last_good_edge_ip = edge_ip
            return reader, writer
        except Exception as exc:
            errors.append(f"{edge_ip}: {type(exc).__name__}")
    raise RuntimeError("direct Telegram edge connect failed (" + ", ".join(errors) + ")")


async def _open_upstream(target: UpstreamTarget) -> tuple[asyncio.StreamReader, asyncio.StreamWriter]:
    errors: list[str] = []
    if EGRESS_MODE in {"auto", "direct"}:
        try:
            return await _open_direct(target)
        except Exception as exc:
            errors.append(str(exc))
            if EGRESS_MODE == "direct":
                raise
    if EGRESS_MODE in {"auto", "socks"} and SOCKS_HOST:
        try:
            return await _open_socks5(target)
        except Exception as exc:
            errors.append(f"socks: {type(exc).__name__}: {exc}")
    if errors:
        raise RuntimeError("; ".join(errors))
    raise RuntimeError("no upstream egress configured")


async def _pipe(reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
    try:
        while True:
            data = await reader.read(65536)
            if not data:
                break
            writer.write(data)
            await writer.drain()
    except (ConnectionError, asyncio.IncompleteReadError, BrokenPipeError):
        pass
    finally:
        try:
            writer.write_eof()
        except Exception:
            pass


async def _close_writer(writer: asyncio.StreamWriter) -> None:
    writer.close()
    try:
        await writer.wait_closed()
    except Exception:
        pass


async def _handle_health(reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
    try:
        await asyncio.wait_for(reader.read(4096), timeout=2)
        writer.write(b"HTTP/1.1 200 OK\r\nContent-Length: 3\r\nConnection: close\r\n\r\nok\n")
        await writer.drain()
    except (ConnectionError, asyncio.TimeoutError):
        pass
    finally:
        await _close_writer(writer)


async def _handle_client(client_reader: asyncio.StreamReader, client_writer: asyncio.StreamWriter) -> None:
    peer = client_writer.get_extra_info("peername")
    upstream_writer: asyncio.StreamWriter | None = None
    try:
        target = UpstreamTarget(TARGET_HOST, TARGET_PORT)
        upstream_reader, upstream_writer = await asyncio.wait_for(
            _open_upstream(target), timeout=CONNECT_TIMEOUT * 2 + 1
        )
        await asyncio.wait_for(
            asyncio.gather(
                _pipe(client_reader, upstream_writer),
                _pipe(upstream_reader, client_writer),
            ),
            timeout=SESSION_TIMEOUT,
        )
    except Exception as exc:
        LOG.warning("relay session from %s failed: %s: %s", peer, type(exc).__name__, exc)
    finally:
        if upstream_writer is not None:
            await _close_writer(upstream_writer)
        await _close_writer(client_writer)


def _drop_privileges() -> None:
    if os.name != "posix" or os.geteuid() != 0:
        return
    user = pwd.getpwnam(os.environ.get("TELEGRAM_RELAY_USER", "nobody"))
    os.setgroups([])
    os.setgid(user.pw_gid)
    os.setuid(user.pw_uid)


async def _run() -> None:
    _validate_config()
    server = await asyncio.start_server(_handle_client, LISTEN_HOST, LISTEN_PORT)
    health_server = await asyncio.start_server(_handle_health, HEALTH_HOST, HEALTH_PORT)
    _drop_privileges()
    loop = asyncio.get_running_loop()
    stop = asyncio.Event()
    for sig in (signal.SIGTERM, signal.SIGINT):
        loop.add_signal_handler(sig, stop.set)

    mode = EGRESS_MODE
    LOG.info(
        "telegram egress relay listening on %s:%s target=%s:%s mode=%s direct_edges=%s socks=%s health=%s:%s",
        LISTEN_HOST,
        LISTEN_PORT,
        TARGET_HOST,
        TARGET_PORT,
        mode,
        ",".join(EDGE_IPS) if EDGE_IPS else "disabled",
        "configured" if SOCKS_HOST else "disabled",
        HEALTH_HOST,
        HEALTH_PORT,
    )
    async with server, health_server:
        serve_task = asyncio.create_task(server.serve_forever())
        health_task = asyncio.create_task(health_server.serve_forever())
        await stop.wait()
        server.close()
        health_server.close()
        await server.wait_closed()
        await health_server.wait_closed()
        for task in (serve_task, health_task):
            task.cancel()
        for task in (serve_task, health_task):
            try:
                await task
            except asyncio.CancelledError:
                pass


if __name__ == "__main__":
    logging.basicConfig(
        level=os.environ.get("TELEGRAM_RELAY_LOG_LEVEL", "INFO").upper(),
        format="%(asctime)s %(levelname)s %(name)s: %(message)s",
    )
    asyncio.run(_run())
