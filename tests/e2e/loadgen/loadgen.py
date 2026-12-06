"""Write load that proves whether a failover lost acknowledged writes.

Each worker keeps one persistent connection, like a pooled application client, and
records every write the server acknowledged. Once the load stops, every acknowledged
key is read back, with its value, from the write endpoint and from each Kvrocks pod.

The last line printed is a JSON report; the end-to-end harness asserts on it.
"""

from __future__ import annotations

import argparse
import json
import os
import signal
import threading
import time
from collections.abc import Iterator, Mapping, Sequence
from dataclasses import dataclass, field
from datetime import UTC, datetime
from typing import Protocol, TypedDict

import redis
from redis.backoff import NoBackoff
from redis.retry import Retry

SOCKET_TIMEOUT_SECONDS = 2.0
PAUSE_AFTER_ERROR_SECONDS = 0.05
VERIFY_BATCH_SIZE = 500
VERIFY_RETRY_SECONDS = 2.0
# Keys listed per pod that holds other keys than the write endpoint, to start looking from.
DIFFERING_KEYS_SAMPLE_SIZE = 5
TLS_DIR = "/tls"
# Stretches without writes at least this long are listed with their time, to be matched
# with what the scenario was doing.
REPORTED_GAP_SECONDS = 1.0
# Errors of one kind closer than this to the previous one belong to the same burst.
ERROR_BURST_SECONDS = 1.0


class KeyReader(Protocol):
    """The part of a Redis client the verification needs."""

    def mget(self, keys: Sequence[str]) -> Sequence[object | None]:
        """Returns the value of each key, or None when it does not exist."""
        ...


@dataclass
class WorkerLog:
    """What one worker observed while writing."""

    acked_keys: list[str] = field(default_factory=list)
    ack_times: list[float] = field(default_factory=list)
    errors: dict[str, int] = field(default_factory=dict)
    # (kind, monotonic time) of every failed write.
    error_times: list[tuple[str, float]] = field(default_factory=list)


def tls_options(check_hostname: bool) -> dict[str, object]:
    """TLS settings of a client, from KVROCKS_TLS and the certificates mounted on /tls.

    Applications check the name of the write endpoint against the server certificate, so the
    load does too. The certificate does not cover the pods: reading them back skips that check.
    """
    if os.environ.get("KVROCKS_TLS") != "1":
        return {}
    return {
        "ssl": True,
        "ssl_ca_certs": f"{TLS_DIR}/ca.crt",
        "ssl_certfile": f"{TLS_DIR}/tls.crt",
        "ssl_keyfile": f"{TLS_DIR}/tls.key",
        "ssl_cert_reqs": "required",
        "ssl_check_hostname": check_hostname,
    }


def connect(host: str, port: int, password: str | None, check_hostname: bool = True) -> redis.Redis:
    """Opens a client with short timeouts, so an outage shows up as errors.

    redis-py retries a failed command three times by default. Retries are turned off: every
    failure is counted, and a write that failed is never sent again.
    """
    return redis.Redis(
        host=host,
        port=port,
        password=password,
        socket_timeout=SOCKET_TIMEOUT_SECONDS,
        socket_connect_timeout=SOCKET_TIMEOUT_SECONDS,
        retry=Retry(NoBackoff(), 0),
        decode_responses=True,
        **tls_options(check_hostname),  # type: ignore[arg-type]
    )


def write_until(
    stop: threading.Event, client: redis.Redis, key_prefix: str, log: WorkerLog
) -> None:
    """Writes new keys until told to stop, recording only acknowledged writes.

    A failed write is never retried under the same key: whether the server applied
    it is unknown, so it must not count as acknowledged.
    """
    sequence = 0
    while not stop.is_set():
        sequence += 1
        key = f"{key_prefix}:{sequence}"
        try:
            client.set(key, sequence)
        except redis.RedisError as error:
            kind = type(error).__name__
            log.errors[kind] = log.errors.get(kind, 0) + 1
            log.error_times.append((kind, time.monotonic()))
            time.sleep(PAUSE_AFTER_ERROR_SECONDS)
            continue
        log.acked_keys.append(key)
        log.ack_times.append(time.monotonic())


def longest_write_gap(ack_times: Sequence[float], started: float, ended: float) -> float:
    """Returns the longest stretch without any acknowledged write, in seconds."""
    points = [started, *sorted(ack_times), ended]
    return max(later - earlier for earlier, later in zip(points, points[1:], strict=False))


def write_gaps(
    ack_times: Sequence[float], started: float, ended: float, at_least: float
) -> list[tuple[float, float]]:
    """Returns (start, length) of every stretch without any acknowledged write.

    Only the stretches of at least `at_least` seconds are kept.
    """
    points = [started, *sorted(ack_times), ended]
    pairs = zip(points, points[1:], strict=False)
    return [(earlier, later - earlier) for earlier, later in pairs if later - earlier >= at_least]


@dataclass
class ErrorBurst:
    """Failed writes of one kind, each within ERROR_BURST_SECONDS of the previous one."""

    kind: str
    start: float
    end: float
    count: int


def error_bursts(error_times: Sequence[tuple[str, float]], within: float) -> list[ErrorBurst]:
    """Groups the failed writes into bursts, in the order they started.

    A count says how often an error happened, not when: the time of each burst is what
    tells which step of the scenario it came from.
    """
    bursts: list[ErrorBurst] = []
    open_burst_by_kind: dict[str, ErrorBurst] = {}
    for kind, at in sorted(error_times, key=lambda error: error[1]):
        burst = open_burst_by_kind.get(kind)
        if burst is not None and at - burst.end <= within:
            burst.end = at
            burst.count += 1
            continue
        burst = ErrorBurst(kind=kind, start=at, end=at, count=1)
        bursts.append(burst)
        open_burst_by_kind[kind] = burst
    return bursts


def time_of_day(wall_clock_at_start: float, started: float, monotonic: float) -> str:
    """Turns a monotonic time of the run into the UTC time of day, to the millisecond."""
    moment = datetime.fromtimestamp(wall_clock_at_start + monotonic - started, UTC)
    return moment.strftime("%H:%M:%S.%f")[:-3]


def batches(keys: Sequence[str], size: int) -> Iterator[Sequence[str]]:
    """Yields the keys in chunks of at most `size`."""
    for start in range(0, len(keys), size):
        yield keys[start : start + size]


def expected_value(key: str) -> str:
    """Returns the value the load wrote under a key: the sequence number that ends it."""
    return key.rsplit(":", 1)[-1]


@dataclass(frozen=True)
class ReadBack:
    """The acknowledged keys a server no longer has, and those holding another value."""

    missing: frozenset[str]
    wrong: frozenset[str]


class ReadBackReport(TypedDict):
    """What the write endpoint and each pod hold, as the JSON report gives it.

    None stands for a server that never answered: what it holds is unknown.
    """

    lost: int | None
    missing_by_pod: dict[str, int | None]
    wrong_values: int | None
    wrong_values_by_pod: dict[str, int | None]
    # Keys a pod misses while the endpoint has them, or has while the endpoint lost them.
    differing_keys_by_pod: dict[str, int | None]
    differing_keys_sample: dict[str, list[str] | None]


def read_back(reader: KeyReader, keys: Sequence[str]) -> ReadBack:
    """Reads every key back and checks it holds the value the load wrote."""
    missing: set[str] = set()
    wrong: set[str] = set()
    for batch in batches(keys, VERIFY_BATCH_SIZE):
        for key, value in zip(batch, reader.mget(batch), strict=True):
            if value is None:
                missing.add(key)
            elif value != expected_value(key):
                wrong.add(key)
    return ReadBack(missing=frozenset(missing), wrong=frozenset(wrong))


def read_back_when_reachable(
    reader: KeyReader,
    keys: Sequence[str],
    timeout_seconds: float,
    endpoint_missing: frozenset[str] | None,
) -> ReadBack | None:
    """Reads the keys back, retrying while the server is unreachable or catching up.

    Args:
        reader: Client of the server to check.
        keys: Keys that were acknowledged.
        timeout_seconds: How long to keep retrying.
        endpoint_missing: For a pod, the keys the write endpoint itself no longer has:
            the pod is still catching up while it misses a key the endpoint has. None
            for the write endpoint, whose first answer is final.

    Returns:
        What the server holds, or None if it never answered.
    """
    deadline = time.monotonic() + timeout_seconds
    read: ReadBack | None = None
    while True:
        try:
            read = read_back(reader, keys)
        except redis.RedisError:
            read = None
        catching_up = (
            endpoint_missing is not None
            and read is not None
            and not read.missing <= endpoint_missing
        )
        if (read is not None and not catching_up) or time.monotonic() >= deadline:
            return read
        time.sleep(VERIFY_RETRY_SECONDS)


def read_back_report(
    endpoint: ReadBack | None, by_pod: Mapping[str, ReadBack | None]
) -> ReadBackReport:
    """Compares what each pod holds with what the write endpoint holds, key by key."""
    differing = {
        host: None if read is None or endpoint is None else read.missing ^ endpoint.missing
        for host, read in by_pod.items()
    }
    return {
        "lost": None if endpoint is None else len(endpoint.missing),
        "missing_by_pod": {
            host: None if read is None else len(read.missing) for host, read in by_pod.items()
        },
        "wrong_values": None if endpoint is None else len(endpoint.wrong),
        "wrong_values_by_pod": {
            host: None if read is None else len(read.wrong) for host, read in by_pod.items()
        },
        "differing_keys_by_pod": {
            host: None if keys is None else len(keys) for host, keys in differing.items()
        },
        "differing_keys_sample": {
            host: None if keys is None else sorted(keys)[:DIFFERING_KEYS_SAMPLE_SIZE]
            for host, keys in differing.items()
        },
    }


def parse_args() -> argparse.Namespace:
    """Parses the command line."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host", required=True, help="write endpoint")
    parser.add_argument("--port", type=int, default=6379)
    parser.add_argument("--workers", type=int, default=4)
    parser.add_argument(
        "--max-duration-seconds", type=float, default=600.0, help="SIGTERM stops the load earlier"
    )
    parser.add_argument("--settle-seconds", type=float, default=30.0)
    parser.add_argument("--verify-timeout-seconds", type=float, default=120.0)
    parser.add_argument("--key-prefix", default="load")
    parser.add_argument("--pod-host", action="append", default=[], help="Kvrocks pod to verify")
    return parser.parse_args()


def main() -> None:
    """Runs the load, verifies it, and prints the JSON report."""
    args = parse_args()
    password = os.environ.get("KVROCKS_PASSWORD") or None

    # The harness sends SIGTERM once the failure under test is over.
    stop = threading.Event()
    signal.signal(signal.SIGTERM, lambda _signum, _frame: stop.set())

    logs = [WorkerLog() for _ in range(args.workers)]
    started = time.monotonic()
    # Monotonic times measure the gaps; this turns them into the time of day.
    wall_clock_at_start = time.time()
    threads = [
        threading.Thread(
            target=write_until,
            args=(stop, connect(args.host, args.port, password), f"{args.key_prefix}:{index}", log),
        )
        for index, log in enumerate(logs)
    ]
    for thread in threads:
        thread.start()
    stop.wait(args.max_duration_seconds)
    stop.set()
    for thread in threads:
        thread.join()
    ended = time.monotonic()

    # Gives the cluster time to finish a failover before reading the keys back.
    time.sleep(args.settle_seconds)

    acked_keys = [key for log in logs for key in log.acked_keys]
    errors: dict[str, int] = {}
    for log in logs:
        for kind, count in log.errors.items():
            errors[kind] = errors.get(kind, 0) + count

    endpoint = read_back_when_reachable(
        connect(args.host, args.port, password),
        acked_keys,
        args.verify_timeout_seconds,
        endpoint_missing=None,
    )
    # An endpoint that never answered: a pod is waited for until it has every key.
    endpoint_missing = frozenset() if endpoint is None else endpoint.missing
    by_pod = {
        host: read_back_when_reachable(
            connect(host, args.port, password, check_hostname=False),
            acked_keys,
            args.verify_timeout_seconds,
            endpoint_missing=endpoint_missing,
        )
        for host in args.pod_host
    }

    ack_times = [t for log in logs for t in log.ack_times]
    gaps = [
        {
            "at": time_of_day(wall_clock_at_start, started, start),
            "seconds": round(length, 2),
        }
        for start, length in write_gaps(ack_times, started, ended, REPORTED_GAP_SECONDS)
    ]
    error_times = [error for log in logs for error in log.error_times]
    bursts = [
        {
            "error": burst.kind,
            "at": time_of_day(wall_clock_at_start, started, burst.start),
            "seconds": round(burst.end - burst.start, 3),
            "count": burst.count,
        }
        for burst in error_bursts(error_times, ERROR_BURST_SECONDS)
    ]
    report = {
        "acked": len(acked_keys),
        **read_back_report(endpoint, by_pod),
        "errors": errors,
        "duration_seconds": round(ended - started, 2),
        "longest_write_gap_seconds": round(longest_write_gap(ack_times, started, ended), 2),
        "write_gaps": gaps,
        "error_bursts": bursts,
    }
    print(json.dumps(report))


if __name__ == "__main__":
    main()
