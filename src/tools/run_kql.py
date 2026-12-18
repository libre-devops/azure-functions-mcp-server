"""run_kql: a scoped, read-only KQL query against an allow-listed Log Analytics workspace.

Three gates in front of every query: the deployment's workspace allow-list (the
ALLOWED_WORKSPACE_IDS app setting, managed by the Terraform), the refusal of cross-resource
functions such as workspace() and adx() that would read outside that workspace, then the identity's
own RBAC (the server needs Log Analytics Reader on the workspace, granted only where the stack
points it). RBAC is the real boundary: the first two are text checks that narrow what a model can
ask for, not a substitute for scoping the identity. The Log Analytics query API is read-only by
design, queries carry a server-side timeout, and results are capped before they reach the model.
"""

import json
import logging
import os
import threading

import azure.functions as func

from lib.kql import (
    MAX_ROWS,
    ensure_query_scoped,
    ensure_workspace_allowed,
    limit_query,
    managed_identity_client_id,
    parse_allowed_workspaces,
    parse_server_timeout,
    parse_timespan_hours,
    shape_tables,
)

bp = func.Blueprint()

# One credential and client per worker process, created on first use: token caching and connection
# reuse then work across calls. Both are safe to share between threads.
_client = None
_client_lock = threading.Lock()


def _get_client():
    global _client
    if _client is None:
        with _client_lock:
            if _client is None:
                # Imported lazily so the module (and tool discovery, and the unit tests) never needs
                # Azure.
                from azure.identity import DefaultAzureCredential
                from azure.monitor.query import LogsQueryClient

                credential = DefaultAzureCredential(
                    managed_identity_client_id=managed_identity_client_id(os.environ)
                )
                _client = LogsQueryClient(credential)
    return _client


@bp.mcp_tool()
@bp.mcp_tool_property(
    arg_name="workspace_id",
    description=(
        "The Log Analytics workspace to query: the workspace GUID (customer id), not the ARM "
        "resource id. Must be on the deployment's allow-list."
    ),
)
@bp.mcp_tool_property(
    arg_name="query",
    description=(
        "The KQL query to run against that workspace's own tables. The Log Analytics query API is "
        "read-only by design. workspace(), app(), resource(), adx(), arg(), cluster() and "
        "database() are refused."
    ),
)
@bp.mcp_tool_property(
    arg_name="timespan_hours",
    description="Optional: how far back to query, in hours. Defaults to 24, capped at 720.",
    is_required=False,
)
def run_kql(workspace_id: str, query: str, timespan_hours: str = None) -> str:
    """Run a read-only KQL query against an allow-listed Azure Log Analytics workspace and return
    the rows as JSON. The workspace must be on this deployment's allow-list, the query must stay in
    that workspace (cross-workspace and cross-service functions are refused), and the server's
    identity needs Log Analytics Reader on it. Results are capped at 100 rows in total and long cells
    are truncated, so ask precise questions (project the columns you need, summarize where you can).
    Errors come back as JSON with isError true and an error message."""
    return _run_kql(workspace_id, query, timespan_hours)


def _run_kql(workspace_id, query, timespan_hours):
    """The tool body, separate from the decorated entry point so the unit tests can call it."""
    try:
        allowed = parse_allowed_workspaces(os.environ.get("ALLOWED_WORKSPACE_IDS"))
        workspace = ensure_workspace_allowed(workspace_id, allowed)
        scoped_query = ensure_query_scoped(query)
        hours = parse_timespan_hours(timespan_hours)
    except ValueError as err:
        logging.warning("run_kql refused: %s", err)
        return _error(str(err))

    from datetime import timedelta

    from azure.core.exceptions import AzureError, HttpResponseError
    from azure.monitor.query import LogsQueryStatus

    sent_query, limited = limit_query(scoped_query, MAX_ROWS)
    server_timeout = parse_server_timeout(os.environ.get("RUN_KQL_SERVER_TIMEOUT_SECONDS"))
    logging.info(
        "run_kql workspace=%s timespan_hours=%s limited=%s query=%s",
        workspace,
        hours,
        limited,
        scoped_query[:2000],
    )

    try:
        result = _get_client().query_workspace(
            workspace,
            sent_query,
            timespan=timedelta(hours=hours),
            server_timeout=server_timeout,
        )
    except HttpResponseError as err:
        status = f"{err.status_code} {err.reason}: " if err.status_code else ""
        return _error(f"{status}{err.message}")
    except AzureError as err:
        return _error(f"{type(err).__name__}: {err}")

    partial = result.status == LogsQueryStatus.PARTIAL
    tables = (result.partial_data if partial else result.tables) or []
    body = {"workspaceId": workspace, "timespanHours": hours}
    body.update(
        shape_tables(
            [(table.name, [str(column) for column in table.columns], table.rows) for table in tables],
            limited=limited,
        )
    )
    if partial:
        body["partial"] = True
        body["partialError"] = str(result.partial_error)

    return json.dumps(body, indent=2, default=str)


def _error(message: str) -> str:
    # Returned as text rather than raised: a raised exception reaches the client as isError with a
    # generic "An error occurred invoking 'run_kql'." from the host, which drops the reason the
    # model needs to correct its query.
    return json.dumps({"isError": True, "error": message}, indent=2)
