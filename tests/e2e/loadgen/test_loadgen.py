"""Unit tests of the load generator's bookkeeping."""

from collections.abc import Iterable, Sequence

import pytest
import redis

import loadgen

NO_KEYS: frozenset[str] = frozenset()


class FakeServer:
    """Stands in for a Redis client: holds some keys, may be down for a while.

    Each key holds the value the load wrote, unless `values` says otherwise.
    """

    def __init__(
        self,
        known_keys: Iterable[str],
        failures_before_answering: int = 0,
        values: dict[str, str] | None = None,
    ) -> None:
        self.values = {key: loadgen.expected_value(key) for key in known_keys} | (values or {})
        self.failures_left = failures_before_answering

    def mget(self, keys: Sequence[str]) -> list[object | None]:
        if self.failures_left > 0:
            self.failures_left -= 1
            raise redis.ConnectionError("down")
        return [self.values.get(key) for key in keys]


class CatchingUpServer(FakeServer):
    """Answers a first time with some keys, then with every key of `all_keys`."""

    def __init__(self, known_keys: Iterable[str], all_keys: Iterable[str]) -> None:
        super().__init__(known_keys)
        self.all_keys = list(all_keys)

    def mget(self, keys: Sequence[str]) -> list[object | None]:
        values = super().mget(keys)
        self.values = {key: loadgen.expected_value(key) for key in self.all_keys}
        return values


def test_longest_write_gap_finds_the_outage_between_acks() -> None:
    # Arrange
    ack_times = [1.0, 2.0, 9.5, 10.0]

    # Act
    gap = loadgen.longest_write_gap(ack_times, started=0.0, ended=10.5)

    # Assert
    assert gap == 7.5


def test_longest_write_gap_without_any_ack_is_the_whole_run() -> None:
    # Act
    gap = loadgen.longest_write_gap([], started=3.0, ended=13.0)

    # Assert
    assert gap == 10.0


def test_write_gaps_lists_every_long_stretch_with_its_start() -> None:
    # Arrange
    ack_times = [1.0, 1.2, 4.0, 4.1, 6.5]

    # Act
    gaps = loadgen.write_gaps(ack_times, started=0.0, ended=7.0, at_least=1.0)

    # Assert
    flat = [value for gap in gaps for value in gap]
    assert flat == pytest.approx([0.0, 1.0, 1.2, 2.8, 4.1, 2.4])


def test_write_gaps_ignores_short_stretches() -> None:
    # Act
    gaps = loadgen.write_gaps([0.5, 1.0, 1.5], started=0.0, ended=2.0, at_least=1.0)

    # Assert
    assert gaps == []


def test_expected_value_is_the_sequence_number_ending_the_key() -> None:
    # Act
    value = loadgen.expected_value("switchover-1a2b:3:417")

    # Assert
    assert value == "417"


def test_read_back_spans_several_batches() -> None:
    # Arrange
    keys = [f"p:0:{index}" for index in range(loadgen.VERIFY_BATCH_SIZE + 10)]
    server = FakeServer(known_keys=keys[:-3])

    # Act
    read = loadgen.read_back(server, keys)

    # Assert
    assert read == loadgen.ReadBack(missing=frozenset(keys[-3:]), wrong=NO_KEYS)


def test_two_servers_missing_different_keys_of_the_same_count_differ() -> None:
    # Arrange
    keys = ["p:0:1", "p:0:2"]
    without_the_first = FakeServer(known_keys=["p:0:2"])
    without_the_second = FakeServer(known_keys=["p:0:1"])

    # Act
    first = loadgen.read_back(without_the_first, keys)
    second = loadgen.read_back(without_the_second, keys)

    # Assert
    assert len(first.missing) == len(second.missing) == 1
    assert first.missing != second.missing


def test_a_wrong_value_is_reported() -> None:
    # Arrange
    keys = ["p:0:1", "p:0:2"]
    server = FakeServer(known_keys=keys, values={"p:0:1": "999"})

    # Act
    read = loadgen.read_back(server, keys)

    # Assert
    assert read == loadgen.ReadBack(missing=NO_KEYS, wrong=frozenset({"p:0:1"}))


def test_read_back_when_reachable_retries_while_the_server_is_down(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    # Arrange
    monkeypatch.setattr(loadgen, "VERIFY_RETRY_SECONDS", 0.0)
    server = FakeServer(known_keys={"p:0:1"}, failures_before_answering=2)

    # Act
    read = loadgen.read_back_when_reachable(
        server, ["p:0:1", "p:0:2"], timeout_seconds=5.0, endpoint_missing=None
    )

    # Assert
    assert read is not None
    assert read.missing == {"p:0:2"}


def test_read_back_when_reachable_reports_a_server_that_never_answers(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    # Arrange
    monkeypatch.setattr(loadgen, "VERIFY_RETRY_SECONDS", 0.0)
    server = FakeServer(known_keys=set(), failures_before_answering=10**6)

    # Act
    read = loadgen.read_back_when_reachable(
        server, ["p:0:1"], timeout_seconds=0.0, endpoint_missing=None
    )

    # Assert
    assert read is None


def test_a_pod_missing_only_what_the_endpoint_lost_is_not_waited_for(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    # Arrange
    monkeypatch.setattr(loadgen, "VERIFY_RETRY_SECONDS", 0.0)
    replica = FakeServer(known_keys={"p:0:1"})

    # Act: a long timeout would make this test hang if the replica were waited for.
    read = loadgen.read_back_when_reachable(
        replica,
        ["p:0:1", "p:0:2"],
        timeout_seconds=3600.0,
        endpoint_missing=frozenset({"p:0:2"}),
    )

    # Assert
    assert read is not None
    assert read.missing == {"p:0:2"}


def test_a_pod_without_a_key_the_endpoint_has_is_waited_for_until_the_timeout(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    # Arrange
    monkeypatch.setattr(loadgen, "VERIFY_RETRY_SECONDS", 0.0)
    replica = FakeServer(known_keys=set())

    # Act
    read = loadgen.read_back_when_reachable(
        replica, ["p:0:1", "p:0:2"], timeout_seconds=0.0, endpoint_missing=NO_KEYS
    )

    # Assert
    assert read is not None
    assert read.missing == {"p:0:1", "p:0:2"}


def test_a_pod_missing_as_many_keys_as_the_endpoint_but_others_is_waited_for(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    # Arrange: the endpoint lost p:0:2; the pod has it but not yet p:0:1.
    monkeypatch.setattr(loadgen, "VERIFY_RETRY_SECONDS", 0.0)
    keys = ["p:0:1", "p:0:2"]
    replica = CatchingUpServer(known_keys={"p:0:2"}, all_keys=keys)

    # Act: a long timeout would make this test hang if the second answer were not taken.
    read = loadgen.read_back_when_reachable(
        replica, keys, timeout_seconds=3600.0, endpoint_missing=frozenset({"p:0:2"})
    )

    # Assert
    assert read == loadgen.ReadBack(missing=NO_KEYS, wrong=NO_KEYS)


def test_read_back_report_counts_the_keys_a_pod_holds_differently_from_the_endpoint() -> None:
    # Arrange: the endpoint lost p:0:1; pod a lost p:0:2 instead, pod b has a wrong value.
    endpoint = loadgen.ReadBack(missing=frozenset({"p:0:1"}), wrong=NO_KEYS)
    by_pod = {
        "a": loadgen.ReadBack(missing=frozenset({"p:0:2"}), wrong=NO_KEYS),
        "b": loadgen.ReadBack(missing=frozenset({"p:0:1"}), wrong=frozenset({"p:0:3"})),
    }

    # Act
    report = loadgen.read_back_report(endpoint, by_pod)

    # Assert
    assert report == {
        "lost": 1,
        "missing_by_pod": {"a": 1, "b": 1},
        "wrong_values": 0,
        "wrong_values_by_pod": {"a": 0, "b": 1},
        "differing_keys_by_pod": {"a": 2, "b": 0},
        "differing_keys_sample": {"a": ["p:0:1", "p:0:2"], "b": []},
    }


def test_read_back_report_samples_at_most_a_few_differing_keys() -> None:
    # Arrange
    endpoint = loadgen.ReadBack(missing=NO_KEYS, wrong=NO_KEYS)
    lost_by_the_pod = frozenset(f"p:0:{index}" for index in range(20))
    by_pod = {"a": loadgen.ReadBack(missing=lost_by_the_pod, wrong=NO_KEYS)}

    # Act
    report = loadgen.read_back_report(endpoint, by_pod)

    # Assert
    sample = report["differing_keys_sample"]["a"]
    assert report["differing_keys_by_pod"] == {"a": 20}
    assert sample is not None
    assert len(sample) == loadgen.DIFFERING_KEYS_SAMPLE_SIZE


def test_read_back_report_leaves_unknown_what_a_silent_server_holds() -> None:
    # Arrange
    by_pod = {"a": loadgen.ReadBack(missing=NO_KEYS, wrong=NO_KEYS), "b": None}

    # Act
    report = loadgen.read_back_report(None, by_pod)

    # Assert
    assert report["lost"] is None
    assert report["wrong_values"] is None
    assert report["missing_by_pod"] == {"a": 0, "b": None}
    assert report["wrong_values_by_pod"] == {"a": 0, "b": None}
    assert report["differing_keys_by_pod"] == {"a": None, "b": None}
    assert report["differing_keys_sample"] == {"a": None, "b": None}


def test_no_tls_options_without_kvrocks_tls(monkeypatch: pytest.MonkeyPatch) -> None:
    # Arrange
    monkeypatch.delenv("KVROCKS_TLS", raising=False)

    # Act
    options = loadgen.tls_options(check_hostname=True)

    # Assert
    assert options == {}


def test_tls_options_present_the_mounted_client_certificate(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    # Arrange
    monkeypatch.setenv("KVROCKS_TLS", "1")

    # Act
    options = loadgen.tls_options(check_hostname=False)

    # Assert
    assert options["ssl"] is True
    assert options["ssl_certfile"] == "/tls/tls.crt"
    assert options["ssl_check_hostname"] is False


def test_error_bursts_groups_errors_of_one_kind_close_in_time() -> None:
    # Arrange
    error_times = [("ReadOnlyError", 10.0), ("ReadOnlyError", 10.4), ("ReadOnlyError", 11.2)]

    # Act
    bursts = loadgen.error_bursts(error_times, within=1.0)

    # Assert
    assert bursts == [loadgen.ErrorBurst(kind="ReadOnlyError", start=10.0, end=11.2, count=3)]


def test_error_bursts_starts_a_new_burst_after_a_longer_pause() -> None:
    # Arrange
    error_times = [("ConnectionError", 5.0), ("ConnectionError", 5.5), ("ConnectionError", 8.0)]

    # Act
    bursts = loadgen.error_bursts(error_times, within=1.0)

    # Assert
    assert [(burst.start, burst.count) for burst in bursts] == [(5.0, 2), (8.0, 1)]


def test_error_bursts_keeps_kinds_apart_in_the_order_they_started() -> None:
    # Arrange: two workers' errors, not in time order, interleaved kinds.
    error_times = [
        ("ReadOnlyError", 20.3),
        ("TimeoutError", 20.0),
        ("ReadOnlyError", 20.1),
        ("TimeoutError", 20.6),
    ]

    # Act
    bursts = loadgen.error_bursts(error_times, within=1.0)

    # Assert
    assert bursts == [
        loadgen.ErrorBurst(kind="TimeoutError", start=20.0, end=20.6, count=2),
        loadgen.ErrorBurst(kind="ReadOnlyError", start=20.1, end=20.3, count=2),
    ]


def test_error_bursts_without_errors_is_empty() -> None:
    # Act
    bursts = loadgen.error_bursts([], within=1.0)

    # Assert
    assert bursts == []


def test_time_of_day_gives_the_utc_time_to_the_millisecond() -> None:
    # Arrange: the run started at 2026-11-21 07:44:16.000 UTC, monotonic time 100.
    wall_clock_at_start = 1795247056.0

    # Act
    moment = loadgen.time_of_day(wall_clock_at_start, started=100.0, monotonic=107.5123)

    # Assert
    assert moment == "07:44:23.512"
