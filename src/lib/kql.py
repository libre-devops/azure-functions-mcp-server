"""Scoped-KQL plumbing shared by the run_kql tool.

Pure functions only: no Azure SDK imports, no network calls, so everything here is exercised
directly by the unit tests. The guardrails live here: the workspace allow-list and the refusal of
cross-resource functions (defence in depth in front of the identity's RBAC, which stays the real
boundary), the timespan bounds, the server-side timeout, and the result caps that keep a chatty
query from flooding the model's context.
"""

import math
import re

MAX_ROWS = 100
MAX_CELL_CHARS = 1000
DEFAULT_TIMESPAN_HOURS = 24
MAX_TIMESPAN_HOURS = 720
DEFAULT_SERVER_TIMEOUT_SECONDS = 60
MAX_SERVER_TIMEOUT_SECONDS = 600

# KQL functions that reach data outside the workspace being queried: other workspaces, classic
# Application Insights apps, resource-context data, Azure Data Explorer clusters and Azure Resource
# Graph. A query using any of them could read whatever the server's identity can read, which is
# wider than the allow-list, so they are refused before the query is sent.
CROSS_RESOURCE_FUNCTIONS = ("workspace", "app", "resource", "adx", "arg", "cluster", "database")

# Matched against the raw query text, case-insensitively, with any whitespace or // line comments
# allowed between the name and the parenthesis. Raw text means a name inside a string literal is
# refused too: a false positive the caller can work around, where parsing strings first would let
# a quoting mistake hide a real call.
_CROSS_RESOURCE_CALL = re.compile(
    r"\b(" + "|".join(CROSS_RESOURCE_FUNCTIONS) + r")(?:\s|//[^\n]*)*\(",
    re.IGNORECASE,
)

# Statements that declare rather than produce a table.
_DECLARATION_KEYWORDS = ("let", "set", "declare", "alias", "restrict", "pattern")

# Operators after which a trailing take is invalid or would change what the query means.
_NO_TAKE_AFTER = re.compile(r"\b(render|fork|facet)\b", re.IGNORECASE)


def parse_allowed_workspaces(setting):
    """Parse the ALLOWED_WORKSPACE_IDS app setting: workspace GUIDs separated by commas (or
    semicolons), case-insensitive, whitespace ignored."""
    if not setting:
        return []
    return [
        token.strip().lower()
        for token in str(setting).replace(";", ",").split(",")
        if token.strip()
    ]


def ensure_workspace_allowed(workspace_id, allowed):
    """Return the normalised workspace id, or raise ValueError when it is missing or not on the
    deployment's allow-list."""
    if workspace_id is None or not str(workspace_id).strip():
        raise ValueError("workspace_id is required")
    if not allowed:
        raise ValueError(
            "no workspaces are allow-listed on this deployment; set ALLOWED_WORKSPACE_IDS"
        )
    normalized = str(workspace_id).strip().lower()
    if normalized not in allowed:
        raise ValueError(f"workspace {workspace_id} is not on this deployment's allow-list")
    return normalized


def ensure_query_scoped(query):
    """Return the query, or raise ValueError when it is missing or calls a cross-resource function
    (workspace(), app(), resource(), adx(), arg(), cluster(), database()).

    This keeps a query inside the workspace the allow-list approved. It is a text check, not a KQL
    parser: the identity's RBAC is still the real boundary, so grant Log Analytics Reader only where
    the server may read."""
    if query is None or not str(query).strip():
        raise ValueError("query is required")
    text = str(query)
    match = _CROSS_RESOURCE_CALL.search(text)
    if match:
        raise ValueError(
            f"query calls {match.group(1).lower()}(), which reads outside the allow-listed "
            "workspace; cross-workspace and cross-service functions ("
            + ", ".join(f"{name}()" for name in CROSS_RESOURCE_FUNCTIONS)
            + ") are refused. Query the workspace's own tables, and pass another allow-listed "
            "workspace as workspace_id to query it instead."
        )
    return text


def parse_timespan_hours(value):
    """Return the query timespan in hours: default 24, capped at 720 (30 days), positive and
    finite."""
    if value is None or (isinstance(value, str) and not value.strip()):
        return DEFAULT_TIMESPAN_HOURS
    try:
        hours = float(value)
    except (TypeError, ValueError):
        raise ValueError(f"timespan_hours must be a number of hours: {value}") from None
    if not math.isfinite(hours) or hours <= 0 or hours > MAX_TIMESPAN_HOURS:
        raise ValueError(f"timespan_hours must be a number above 0 and at most {MAX_TIMESPAN_HOURS}")
    return hours


def parse_server_timeout(setting):
    """Return the server-side query timeout in seconds from the RUN_KQL_SERVER_TIMEOUT_SECONDS app
    setting: default 60, between 1 and 600 (the Log Analytics API's maximum). A value that is not a
    whole number in range falls back to the default rather than failing every call."""
    try:
        seconds = int(str(setting).strip())
    except (TypeError, ValueError):
        return DEFAULT_SERVER_TIMEOUT_SECONDS
    if seconds < 1 or seconds > MAX_SERVER_TIMEOUT_SECONDS:
        return DEFAULT_SERVER_TIMEOUT_SECONDS
    return seconds


def managed_identity_client_id(environ):
    """Return the client id of the managed identity run_kql authenticates as.

    AZURE_CLIENT_ID wins when set. Otherwise the user-assigned identity the host already uses for
    its storage (AzureWebJobsStorage__clientId, written by the flex-consumption-function-app module),
    which is the one identity the stack grants Log Analytics Reader. None leaves the choice to
    DefaultAzureCredential (the system-assigned identity in Azure, your az login locally)."""
    for name in ("AZURE_CLIENT_ID", "AzureWebJobsStorage__clientId"):
        value = environ.get(name)
        if value and str(value).strip():
            return str(value).strip()
    return None


def _mask_literals(query):
    """Return the query with string literals replaced by S and // comments by spaces, keeping its
    length and line breaks, or None when a literal is not closed. Used only to decide whether a take
    can be appended safely, never for the security check."""
    out = []
    i, n = 0, len(query)
    while i < n:
        if query.startswith("//", i):
            end = query.find("\n", i)
            end = n if end == -1 else end
            out.append(" " * (end - i))
            i = end
        elif query.startswith("```", i):
            end = query.find("```", i + 3)
            if end == -1:
                return None
            end += 3
            out.append("".join("\n" if c == "\n" else "S" for c in query[i:end]))
            i = end
        elif query[i] in "\"'":
            quote = query[i]
            verbatim = i > 0 and query[i - 1] == "@"
            j = i + 1
            while j < n:
                if not verbatim and query[j] == "\\":
                    j += 2
                    continue
                if query[j] == quote:
                    if verbatim and j + 1 < n and query[j + 1] == quote:
                        j += 2
                        continue
                    break
                if query[j] == "\n" and not verbatim:
                    return None
                j += 1
            if j >= n:
                return None
            out.append("".join("\n" if c == "\n" else "S" for c in query[i : j + 1]))
            i = j + 1
        else:
            out.append(query[i])
            i += 1
    return "".join(out)


def limit_query(query, max_rows=MAX_ROWS):
    """Append `| take <max_rows + 1>` to the query when that is safe, so the service returns at most
    one row more than the cap instead of the whole result. Returns (query, limited).

    The take is only added when the query ends in a single tabular expression (let and other
    declaration statements before it are fine), and not after render, fork or facet. Anything else
    (several result tables, unclosed literals or brackets) is sent unchanged and capped after it
    arrives."""
    masked = _mask_literals(query)
    if masked is None or _NO_TAKE_AFTER.search(masked):
        return query, False

    statements, current, depth = [], [], 0
    for char in masked:
        if char in "([{":
            depth += 1
        elif char in ")]}":
            depth -= 1
            if depth < 0:
                return query, False
        if char == ";" and depth == 0:
            statements.append("".join(current))
            current = []
        else:
            current.append(char)
    if depth != 0:
        return query, False
    statements.append("".join(current))

    declarations = [
        s.split(None, 1)[0].lower() in _DECLARATION_KEYWORDS for s in statements if s.strip()
    ]
    if declarations.count(False) != 1 or declarations[-1]:
        return query, False

    # Cut after the last character of code or literal, dropping trailing semicolons and comments.
    end = max(i for i, c in enumerate(masked) if not c.isspace() and c != ";")
    return f"{query[: end + 1]}\n| take {max_rows + 1}", True


def _shape_cell(cell, max_cell_chars):
    if cell is None or isinstance(cell, (int, float, bool)):
        return cell
    value = str(cell)
    if len(value) > max_cell_chars:
        value = value[:max_cell_chars] + "... (truncated)"
    return value


def shape_table(columns, rows, max_rows=MAX_ROWS, max_cell_chars=MAX_CELL_CHARS):
    """Shape a result table into row dicts, capping the row count and the size of any single
    cell so one query cannot flood the model's context. Numbers, booleans, and nulls pass
    through; everything else becomes a string."""
    rows = list(rows)
    shaped = [
        {str(column): _shape_cell(cell, max_cell_chars) for column, cell in zip(columns, row)}
        for row in rows[:max_rows]
    ]
    return {
        "rows": shaped,
        "rowCount": len(shaped),
        "truncated": len(rows) > max_rows,
    }


def shape_tables(tables, max_rows=MAX_ROWS, max_cell_chars=MAX_CELL_CHARS, limited=False):
    """Shape every result table, sharing one row budget across them.

    tables is a list of (name, columns, rows). The first table's rows, rowCount and truncated sit at
    the top level, as they always have; any further tables (several tabular statements, fork) are
    listed under additionalTables. limited says the query carried a trailing take of max_rows + 1, so
    a full first table means the query matched more rows than were returned, not exactly that many.
    When anything was cut, note says so in words the model can act on."""
    budget = max_rows
    shaped_tables, dropped_rows = [], 0
    for name, columns, rows in tables:
        rows = list(rows)
        shaped = shape_table(columns, rows, max_rows=budget, max_cell_chars=max_cell_chars)
        shaped["name"] = str(name)
        budget -= shaped["rowCount"]
        dropped_rows += len(rows) - shaped["rowCount"]
        shaped_tables.append(shaped)

    if not shaped_tables:
        return {"rows": [], "rowCount": 0, "truncated": False}

    first = shaped_tables[0]
    body = {"rows": first["rows"], "rowCount": first["rowCount"], "truncated": first["truncated"]}
    if len(shaped_tables) > 1:
        body["additionalTables"] = [
            {key: table[key] for key in ("name", "rows", "rowCount", "truncated")}
            for table in shaped_tables[1:]
        ]

    if any(table["truncated"] for table in shaped_tables):
        if limited:
            detail = f"the query matched more than {max_rows} rows"
        else:
            detail = f"{dropped_rows} rows were dropped"
        body["note"] = (
            f"Results are capped at {max_rows} rows in total and {detail}. Filter, summarize or "
            "project in KQL to get the rows you need."
        )
    return body
