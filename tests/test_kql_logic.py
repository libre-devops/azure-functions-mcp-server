"""The pure guardrail logic in front of run_kql: the allow-list, the refusal of cross-resource
functions, the timespan and timeout bounds, the identity choice, the trailing take, and the result
caps that protect the model's context."""

import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "src"))

from lib.kql import (
    DEFAULT_SERVER_TIMEOUT_SECONDS,
    ensure_query_scoped,
    ensure_workspace_allowed,
    limit_query,
    managed_identity_client_id,
    parse_allowed_workspaces,
    parse_server_timeout,
    parse_timespan_hours,
    shape_table,
    shape_tables,
)


class TestAllowList:
    def test_the_setting_parses_commas_semicolons_and_whitespace(self):
        assert parse_allowed_workspaces(" AAA , bbb ;CCC,, ") == ["aaa", "bbb", "ccc"]

    @pytest.mark.parametrize("setting", [None, "", "   "])
    def test_an_absent_setting_means_nothing_is_allowed(self, setting):
        assert parse_allowed_workspaces(setting) == []

    def test_an_allowed_workspace_passes_case_insensitively(self):
        assert ensure_workspace_allowed("ABC-123", ["abc-123"]) == "abc-123"

    def test_a_workspace_off_the_list_is_refused(self):
        with pytest.raises(ValueError, match="not on this deployment's allow-list"):
            ensure_workspace_allowed("abc", ["def"])

    def test_an_empty_allow_list_refuses_everything(self):
        with pytest.raises(ValueError, match="no workspaces are allow-listed"):
            ensure_workspace_allowed("abc", [])

    @pytest.mark.parametrize("workspace", [None, "", "  "])
    def test_a_missing_workspace_id_is_refused(self, workspace):
        with pytest.raises(ValueError, match="workspace_id is required"):
            ensure_workspace_allowed(workspace, ["abc"])


class TestCrossResourceRefusal:
    @pytest.mark.parametrize(
        "query",
        [
            'workspace("00000000-0000-0000-0000-000000000001").Heartbeat | count',
            "union Heartbeat, workspace('00000000-0000-0000-0000-000000000001').Heartbeat",
            'app("00000000-0000-0000-0000-000000000001").requests | take 1',
            'resource("/subscriptions/x/resourceGroups/y").Heartbeat',
            'adx("https://help.kusto.windows.net/Samples").StormEvents | take 1',
            'arg("").Resources | take 1',
            "cluster('help').database('Samples').StormEvents",
            "database('Samples').StormEvents",
            # Case, whitespace and line comments between the name and the parenthesis.
            'WORKSPACE("x").Heartbeat',
            'Workspace  ("x").Heartbeat',
            'workspace\n\t("x").Heartbeat',
            'workspace // sneaky\n("x").Heartbeat',
            # Hidden in a let, a function body, a search or a find.
            'let other = workspace("x").SecurityEvent; other | count',
            'let f = () { app("x").requests }; f()',
            'search in (workspace("x").Heartbeat) "error"',
            'find in (Heartbeat, app("x").requests) where true',
            # After a URL-like literal that starts with //.
            'print "https://example.test" | union workspace("x").Heartbeat',
            # An expression that subtracts a call is still a call.
            "print x = 1-app('x').requests",
        ],
    )
    def test_cross_resource_functions_are_refused(self, query):
        with pytest.raises(ValueError, match="cross-workspace and cross-service functions"):
            ensure_query_scoped(query)

    def test_the_refusal_names_the_function_it_found(self):
        with pytest.raises(ValueError, match=r"query calls adx\(\)"):
            ensure_query_scoped('ADX ("https://c.kusto.windows.net/db").T')

    @pytest.mark.parametrize(
        "query",
        [
            "Heartbeat | summarize count() by Computer",
            "SigninLogs | summarize arg_max(TimeGenerated, *) by UserPrincipalName",
            "AppRequests | where AppRoleName == 'api' | take 5",
            "StorageBlobLogs | extend resource_name = tostring(split(_ResourceId, '/')[8])",
            "print workspace = 'mine', app = 1",
            "my_app(1)",
            "AzureActivity | where ResourceProvider == 'Microsoft.Web' | project Resource",
        ],
    )
    def test_ordinary_queries_pass(self, query):
        assert ensure_query_scoped(query) == query

    def test_a_name_inside_a_string_literal_is_refused_on_purpose(self):
        # Accepted false positive: the check reads raw text so a quoting trick cannot hide a call.
        with pytest.raises(ValueError):
            ensure_query_scoped('print note = "see workspace(x)"')

    @pytest.mark.parametrize("query", [None, "", "   "])
    def test_a_missing_query_is_refused(self, query):
        with pytest.raises(ValueError, match="query is required"):
            ensure_query_scoped(query)


class TestTimespan:
    @pytest.mark.parametrize(("value", "expected"), [(None, 24), ("", 24), ("  ", 24), ("6", 6.0), (12, 12.0), ("0.5", 0.5)])
    def test_defaults_and_numeric_values(self, value, expected):
        assert parse_timespan_hours(value) == expected

    @pytest.mark.parametrize("value", ["abc", "0", "-1", "9999", 721])
    def test_out_of_bounds_or_garbage_is_refused(self, value):
        with pytest.raises(ValueError):
            parse_timespan_hours(value)

    @pytest.mark.parametrize("value", ["nan", "NaN", "inf", "-inf", "Infinity", float("nan"), float("inf"), "1e400"])
    def test_non_finite_values_are_refused(self, value):
        with pytest.raises(ValueError, match="timespan_hours must be"):
            parse_timespan_hours(value)


class TestServerTimeout:
    @pytest.mark.parametrize(("setting", "expected"), [("30", 30), (" 600 ", 600), ("1", 1), (90, 90)])
    def test_whole_seconds_in_range_are_used(self, setting, expected):
        assert parse_server_timeout(setting) == expected

    @pytest.mark.parametrize("setting", [None, "", "abc", "0", "-5", "601", "1.5", "nan"])
    def test_anything_else_falls_back_to_the_default(self, setting):
        assert parse_server_timeout(setting) == DEFAULT_SERVER_TIMEOUT_SECONDS


class TestManagedIdentityChoice:
    def test_azure_client_id_wins(self):
        env = {"AZURE_CLIENT_ID": "a", "AzureWebJobsStorage__clientId": "b"}
        assert managed_identity_client_id(env) == "a"

    def test_falls_back_to_the_host_storage_identity(self):
        assert managed_identity_client_id({"AzureWebJobsStorage__clientId": " b "}) == "b"

    @pytest.mark.parametrize("env", [{}, {"AZURE_CLIENT_ID": "  ", "AzureWebJobsStorage__clientId": ""}])
    def test_none_when_neither_is_set(self, env):
        assert managed_identity_client_id(env) is None


class TestLimitQuery:
    @pytest.mark.parametrize(
        ("query", "expected"),
        [
            ("Heartbeat | count", "Heartbeat | count\n| take 101"),
            ("Heartbeat\n| where Computer == 'a;b'\n", "Heartbeat\n| where Computer == 'a;b'\n| take 101"),
            ("let x = 5; Heartbeat | take x;", "let x = 5; Heartbeat | take x\n| take 101"),
            ("let f = () { Heartbeat | take 1; }; f()", "let f = () { Heartbeat | take 1; }; f()\n| take 101"),
            ("Heartbeat | count // the total", "Heartbeat | count\n| take 101"),
            ('print s = "render; fork"', 'print s = "render; fork"\n| take 101'),
            ("print s = @'C:\\temp\\'", "print s = @'C:\\temp\\'\n| take 101"),
            ("datatable(a:int)[1, 2, 3]", "datatable(a:int)[1, 2, 3]\n| take 101"),
        ],
    )
    def test_a_single_tabular_expression_gets_a_take(self, query, expected):
        assert limit_query(query, 100) == (expected, True)

    @pytest.mark.parametrize(
        "query",
        [
            "Heartbeat | summarize count() by bin(TimeGenerated, 1h) | render timechart",
            "StormEvents | fork (take 1) (count)",
            "StormEvents | facet by State",
            "Heartbeat | count; SigninLogs | count",
            "print s = 'unclosed",
            "Heartbeat | where (Computer == 'a'",
            "// only a comment",
        ],
    )
    def test_anything_else_is_sent_unchanged(self, query):
        assert limit_query(query, 100) == (query, False)


class TestShapeTable:
    def test_rows_become_dicts_keyed_by_column(self):
        shaped = shape_table(["name", "count"], [["a", 1], ["b", 2]])

        assert shaped["rows"] == [{"name": "a", "count": 1}, {"name": "b", "count": 2}]
        assert shaped["rowCount"] == 2
        assert shaped["truncated"] is False

    def test_the_row_cap_truncates_and_says_so(self):
        shaped = shape_table(["n"], [[i] for i in range(150)], max_rows=100)

        assert shaped["rowCount"] == 100
        assert shaped["truncated"] is True

    def test_long_cells_are_truncated_with_a_marker(self):
        shaped = shape_table(["blob"], [["x" * 2000]], max_cell_chars=100)

        cell = shaped["rows"][0]["blob"]
        assert cell.endswith("... (truncated)")
        assert len(cell) == 100 + len("... (truncated)")

    def test_numbers_booleans_and_nulls_pass_through_untouched(self):
        shaped = shape_table(["a", "b", "c", "d"], [[1, 2.5, True, None]])

        assert shaped["rows"][0] == {"a": 1, "b": 2.5, "c": True, "d": None}

    def test_non_primitive_cells_become_strings(self):
        shaped = shape_table(["when"], [[__import__("datetime").datetime(2026, 7, 22, 12, 0)]])

        assert isinstance(shaped["rows"][0]["when"], str)
        assert "2026" in shaped["rows"][0]["when"]

    def test_rows_can_be_a_generator(self):
        shaped = shape_table(["n"], ([i] for i in range(3)), max_rows=2)

        assert shaped["rowCount"] == 2
        assert shaped["truncated"] is True


class TestShapeTables:
    def test_one_table_keeps_the_original_shape(self):
        body = shape_tables([("PrimaryResult", ["n"], [[1], [2]])])

        assert body == {"rows": [{"n": 1}, {"n": 2}], "rowCount": 2, "truncated": False}

    def test_no_tables_is_an_empty_result(self):
        assert shape_tables([]) == {"rows": [], "rowCount": 0, "truncated": False}

    def test_further_tables_are_returned_within_one_row_budget(self):
        body = shape_tables(
            [("first", ["n"], [[i] for i in range(3)]), ("second", ["m"], [[i] for i in range(5)])],
            max_rows=5,
        )

        assert body["rowCount"] == 3
        assert body["truncated"] is False
        assert body["additionalTables"] == [
            {"name": "second", "rows": [{"m": 0}, {"m": 1}], "rowCount": 2, "truncated": True}
        ]
        assert "3 rows were dropped" in body["note"]

    def test_a_table_past_the_budget_is_listed_empty_and_truncated(self):
        body = shape_tables([("first", ["n"], [[1], [2]]), ("second", ["m"], [[1]])], max_rows=2)

        assert body["additionalTables"][0]["rowCount"] == 0
        assert body["additionalTables"][0]["truncated"] is True

    def test_a_limited_query_that_fills_the_take_says_more_rows_matched(self):
        body = shape_tables([("t", ["n"], [[i] for i in range(101)])], max_rows=100, limited=True)

        assert body["rowCount"] == 100
        assert body["truncated"] is True
        assert "matched more than 100 rows" in body["note"]

    def test_a_limited_query_with_exactly_the_cap_is_not_truncated(self):
        body = shape_tables([("t", ["n"], [[i] for i in range(100)])], max_rows=100, limited=True)

        assert body["truncated"] is False
        assert "note" not in body
