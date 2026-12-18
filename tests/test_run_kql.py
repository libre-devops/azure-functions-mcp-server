"""The run_kql tool body against a fake Log Analytics client: what reaches the service, how results
and failures come back, and that refused queries never leave the process."""

import json
import sys
from pathlib import Path
from types import SimpleNamespace

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "src"))

from azure.core.exceptions import HttpResponseError, ServiceRequestError
from azure.monitor.query import LogsQueryStatus

from tools import run_kql as tool

WORKSPACE = "11111111-1111-1111-1111-111111111111"


def _table(name, columns, rows):
    return SimpleNamespace(name=name, columns=columns, rows=rows)


class FakeClient:
    def __init__(self, result=None, error=None):
        self.result = result
        self.error = error
        self.calls = []

    def query_workspace(self, workspace_id, query, **kwargs):
        self.calls.append({"workspace_id": workspace_id, "query": query, **kwargs})
        if self.error is not None:
            raise self.error
        return self.result


@pytest.fixture
def client(monkeypatch):
    fake = FakeClient(
        result=SimpleNamespace(
            status=LogsQueryStatus.SUCCESS,
            tables=[_table("PrimaryResult", ["greeting"], [["hello"]])],
        )
    )
    monkeypatch.setattr(tool, "_get_client", lambda: fake)
    monkeypatch.setenv("ALLOWED_WORKSPACE_IDS", WORKSPACE)
    monkeypatch.delenv("RUN_KQL_SERVER_TIMEOUT_SECONDS", raising=False)
    return fake


def _call(workspace_id=WORKSPACE, query="print greeting = 'hello'", timespan_hours=None):
    return json.loads(tool._run_kql(workspace_id, query, timespan_hours))


def test_a_query_runs_with_a_take_and_the_default_timeout(client):
    body = _call()

    assert body["rows"] == [{"greeting": "hello"}]
    assert body["workspaceId"] == WORKSPACE
    assert body["timespanHours"] == 24
    call = client.calls[0]
    assert call["query"] == "print greeting = 'hello'\n| take 101"
    assert call["server_timeout"] == 60
    assert call["timespan"].total_seconds() == 24 * 3600


def test_the_timeout_comes_from_the_app_setting(client, monkeypatch):
    monkeypatch.setenv("RUN_KQL_SERVER_TIMEOUT_SECONDS", "120")

    _call()

    assert client.calls[0]["server_timeout"] == 120


@pytest.mark.parametrize(
    ("arguments", "message"),
    [
        ({"workspace_id": "22222222-2222-2222-2222-222222222222"}, "allow-list"),
        ({"query": 'workspace("22222222-2222-2222-2222-222222222222").Heartbeat'}, "workspace()"),
        ({"query": "union Heartbeat, adx('https://c.kusto.windows.net/db').T"}, "adx()"),
        ({"timespan_hours": "nan"}, "timespan_hours"),
        ({"query": "  "}, "query is required"),
    ],
)
def test_refusals_never_reach_the_service(client, arguments, message):
    body = _call(**arguments)

    assert body["isError"] is True
    assert message in body["error"]
    assert client.calls == []


def test_service_errors_come_back_marked_as_errors(client):
    client.error = HttpResponseError(message="Syntax error near 'wher'")

    body = _call()

    assert body["isError"] is True
    assert "Syntax error" in body["error"]


def test_transport_errors_come_back_marked_as_errors(client):
    client.error = ServiceRequestError("connection reset")

    body = _call()

    assert body["isError"] is True
    assert "ServiceRequestError" in body["error"]


def test_partial_results_return_the_data_and_the_error(client):
    client.result = SimpleNamespace(
        status=LogsQueryStatus.PARTIAL,
        partial_data=[_table("PrimaryResult", ["n"], [[1]])],
        partial_error="query exceeded a limit",
    )

    body = _call(query="Heartbeat | count")

    assert body["rows"] == [{"n": 1}]
    assert body["partial"] is True
    assert body["partialError"] == "query exceeded a limit"


def test_every_table_is_returned(client):
    client.result = SimpleNamespace(
        status=LogsQueryStatus.SUCCESS,
        tables=[_table("a", ["n"], [[1]]), _table("b", ["m"], [[2]])],
    )

    body = _call(query="Heartbeat | count; SigninLogs | count")

    assert client.calls[0]["query"] == "Heartbeat | count; SigninLogs | count"
    assert body["rows"] == [{"n": 1}]
    assert body["additionalTables"] == [{"name": "b", "rows": [{"m": 2}], "rowCount": 1, "truncated": False}]


def test_a_full_take_is_reported_as_truncated(client):
    client.result = SimpleNamespace(
        status=LogsQueryStatus.SUCCESS,
        tables=[_table("PrimaryResult", ["n"], [[i] for i in range(101)])],
    )

    body = _call(query="Heartbeat")

    assert body["rowCount"] == 100
    assert body["truncated"] is True
    assert "matched more than 100 rows" in body["note"]
