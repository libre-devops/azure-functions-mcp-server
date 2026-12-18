<div align="center">
  <a href="https://libredevops.org">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="https://libredevops.org/assets/libre-devops-white.png">
      <img alt="Libre DevOps" src="https://libredevops.org/assets/libre-devops-black.png" width="300">
    </picture>
  </a>
</div>

# azure-functions-mcp-server

A remote MCP server hosted on Azure Functions: scoped, read-only Azure estate tools that AI
agents (Security Copilot among them) can reach over MCP, built basic but extensible, so wiring in
your own tool is dropping one Python file into a folder.

[![CI](https://github.com/libre-devops/azure-functions-mcp-server/actions/workflows/ci.yml/badge.svg)](https://github.com/libre-devops/azure-functions-mcp-server/actions/workflows/ci.yml)
[![License](https://img.shields.io/github/license/libre-devops/azure-functions-mcp-server)](./LICENSE)

## Overview

Azure Functions hosts remote [MCP](https://modelcontextprotocol.io) servers natively: the GA MCP
extension handles the protocol (JSON-RPC framing, tool discovery, the Streamable HTTP transport
at `/runtime/webhooks/mcp`) and your functions become the tools. This repo is the Libre DevOps
take on that: a Python function app on a Flex Consumption plan, deployed by Terraform composed
entirely from the published estate modules, with unit tests, plan-time Terraform tests, a pwsh
justfile, CI with tflint and a gated trivy scan, CodeQL, dependabot, and a smoke that speaks real
MCP against the deployed server.

The launch tool:

| Tool | Needs | Answers |
| --- | --- | --- |
| `run_kql` | Log Analytics Reader on allow-listed workspaces | A read-only KQL query against an Azure Log Analytics workspace. Three gates in front of every query: the deployment's workspace allow-list (an app setting the Terraform manages), the refusal of cross-resource functions (`workspace()`, `app()`, `resource()`, `adx()`, `arg()`, `cluster()`, `database()`), then the identity's own RBAC. Queries carry a server-side timeout (60 seconds by default) and results are capped (100 rows across all result tables, long cells truncated) so one query cannot flood a model's context. |

The Log Analytics query API is read-only by design, so the tool cannot mutate anything no matter
what it is asked.

RBAC is the real boundary. The allow-list and the cross-resource check are text checks on the
tool's arguments that narrow what a model can ask for; they are not a KQL parser, and a stored
function in an allowed workspace still runs with the server's identity. Grant Log Analytics Reader
only on workspaces the server may read in full. The cross-resource check reads the raw query text,
so one of those names followed by a parenthesis inside a string literal is refused too.

When a query is a single tabular expression, the tool appends `| take 101` so the service returns
at most one row past the cap rather than the whole result; anything else (several result tables,
`render`, `fork`, `facet`) is sent unchanged and capped once it arrives. The result says when rows
were cut (`truncated`, plus a `note`), and further result tables come back under
`additionalTables`. Errors come back as JSON with `"isError": true` and an `error` message, as tool
output rather than a raised exception: a raised exception reaches the client as a generic "An error
occurred invoking 'run_kql'." and the model loses the reason it needs to fix its query.

## Wiring in your own tool

The whole mechanism is one convention: every module in `src/tools/` that exposes a module-level
`bp` (an `azure.functions.Blueprint`) is discovered and registered by `src/function_app.py`.
Adding a tool is adding a file:

```python
# src/tools/my_tool.py
import azure.functions as func

bp = func.Blueprint()

@bp.mcp_tool()
@bp.mcp_tool_property(arg_name="thing", description="What to frob.")
def my_tool(thing: str) -> str:
    """One or two sentences describing the tool; the model reads this to decide when to call it."""
    return f"frobbed {thing}"
```

Nothing else needs touching: no registry, no config, no edits to existing files. The function
name is the tool name, the docstring is the tool description, and `mcp_tool_property` declares
the arguments. Keep business logic in `src/lib/` as pure functions so the unit tests can drive it
without Azure; the tool discovery test will insist your tool carries a real description. Keep
tool inputs to primitive types (Security Copilot imports nothing else), and keep tools
non-destructive: read tools compose safely, and Security Copilot refuses tools marked
destructive anyway.

## Deploy

Two paths, chosen entirely by tfvars.

**Standalone** (the default) seeds a small Log Analytics workspace, so `run_kql` has something
real to answer the moment the deploy lands:

```bash
az login
export ARM_SUBSCRIPTION_ID=$(az account show --query id -o tsv)
cp terraform/terraform.tfvars.example terraform/terraform.tfvars   # then make it yours (owner tag etc.)
just apply       # the stack: function app, identity, test workspace, Log Analytics Reader grant
just package     # zip the source (dependencies build remotely on deploy)
just deploy      # push the zip to the app
just smoke       # a real MCP session: initialize, tools/list, the allow-list refusal, a live query
```

**Bring your own workspaces** deploys nothing but the function and points it at the Log Analytics
workspaces you already have: start from `terraform/terraform.tfvars.byon.example` instead, which
sets `deploy_test_law = false` and lists your `workspace_scopes` (LAW ARM resource IDs, in any
subscription the deploying identity can read; order does not matter). The server's identity gets
Log Analytics Reader on exactly those, and their workspace GUIDs become the tool's allow-list. Same
`just` steps afterwards.

State is local and gitignored; this is a deploy-into-your-tenant tool, not a shared pipeline. The
stack needs Terraform 1.17 or later and azurerm 5.

### Locking it down

Every option below is off by default, so a default deploy adds nothing that is billed and changes
nothing for existing clients. Set them in `terraform.tfvars`.

| Input | What it does |
| --- | --- |
| `inbound_allow_list` | App Service access restrictions on the MCP endpoint: once it lists anything, every other source gets a 403. Entries take a CIDR `ip_address` or a `service_tag`. For API Management in front, use a classic-tier instance's public IP addresses; the `ApiManagement` service tag is the management plane, not the gateway, and is refused. The deployment (SCM) site stays open so `just deploy` keeps working. |
| `entra_authentication` | Built-in MCP server authorisation: App Service authentication with Entra ID, the protected resource metadata scopes (`WEBSITE_AUTH_PRM_DEFAULT_WITH_SCOPES`), and the MCP extension's webhook level set to Anonymous by app setting so the token, not the system key, is the gate. Needs an app registration you create (a `user_impersonation` scope, your MCP clients pre-authorised); list the client application ids that may call in `allowed_client_application_ids`. `just smoke` and `just mcp-key` speak key auth only. |
| `app_insights_id` | An existing Application Insights component (any subscription). The app logs there, tool calls included (each call logs the workspace, timespan and query), with Entra ID ingestion: the identity gets Monitoring Metrics Publisher on it. Ingestion is billed on that component. |
| `query_timeout_seconds` | The server-side timeout for each query (default 60, at most 600). |
| `output_mcp_extension_key` | Reads the `mcp_extension` key at apply into the sensitive `mcp_extension_key` output, for an API Management named value. It puts the key in the state; turn it on after the first `just deploy`, since the key only exists once the host has started. |

### Behind API Management

[terraform-azapi-api-management-mcp](https://github.com/libre-devops/terraform-azapi-api-management-mcp)
puts this server behind an API Management gateway as a passthrough MCP server. Give it
`backend_url = "https://<function_hostname>/runtime/webhooks"` (the passthrough server's `/mcp`
endpoint template goes after it, as in Microsoft's samples, where `serviceUrl` is the base and
`uriTemplate` the path), send the key from a secret named value with a `set-header` policy for
`x-functions-key` (the `mcp_extension_key` output fills it), and lock the app to the gateway with
`inbound_allow_list`.

### Upgrading an existing deployment

The grants now go to the user-assigned identity only, keyed by workspace resource id. The test
workspace grant moves by itself (a `moved` block keeps the user-assigned grant; the
system-assigned one is destroyed). Bring-your-own grants were keyed by list position, so a plan
replaces them, which leaves a short gap while the new grant propagates. To keep them instead, move
each user-assigned grant (`p1` in the old key) before you apply, using the lower-cased resource id:

```bash
terraform -chdir=terraform state mv \
  'module.role_assignment.azurerm_role_assignment.this["byon-law-reader-0|r0|p1"]' \
  'module.role_assignment.azurerm_role_assignment.this["byon-law-reader-/subscriptions/<sub>/resourcegroups/<rg>/providers/microsoft.operationalinsights/workspaces/<name>|r0|p0"]'
```

## Connect a client

The server speaks Streamable HTTP at `/runtime/webhooks/mcp`. Run `just mcp-key` for the endpoint
and the `mcp_extension` system key, then give any MCP client the pair; the key travels in the
`x-functions-key` header. `<function_hostname>` below is the `function_hostname` output, which
already includes `.azurewebsites.net`. For GitHub Copilot in VS Code, a `.vscode/mcp.json` like
this prompts for the key rather than committing it:

```json
{
    "inputs": [
        {
            "type": "promptString",
            "id": "functions-mcp-key",
            "description": "The mcp_extension system key (just mcp-key)",
            "password": true
        }
    ],
    "servers": {
        "libre-devops-azure-tools": {
            "type": "http",
            "url": "https://<function_hostname>/runtime/webhooks/mcp",
            "headers": {
                "x-functions-key": "${input:functions-mcp-key}"
            }
        }
    }
}
```

### Security Copilot

Security Copilot consumes MCP servers as custom plugins (Preview) via a YAML manifest;
[`manifests/security-copilot.yaml`](./manifests/security-copilot.yaml) is this server's manifest,
ready to fill in and upload. One hard requirement to know: the manifest can only express OAuth or
Entra delegated auth, so the default key-auth deployment cannot be registered there. Deploy with
`entra_authentication` set first (App Service authentication on the app, against an Entra app
registration exposing a `user_impersonation` scope, with the key requirement switched off); the
manifest documents that shape. Every header-capable MCP client works with the key.

## Notes

- The MCP endpoint is platform-provided; nothing MCP-specific exists at the ARM layer, which is
  why the Terraform is nothing but the estate's standard flex function app composition plus a
  workspace and a role grant. The one provider gap worth knowing: the azurerm host-keys data
  source does not expose the `mcp_extension` system key, so `just mcp-key` and `just smoke` read
  it with the az CLI instead, which keeps it out of Terraform state. `output_mcp_extension_key`
  reads it with azapi when you do want it in Terraform.
- `run_kql` authenticates outward with `DefaultAzureCredential`, pinned to the app's user-assigned
  identity, and only that identity holds Log Analytics Reader. The client id comes from
  `AZURE_CLIENT_ID` when set, otherwise from `AzureWebJobsStorage__clientId`, which the flex module
  writes for the same identity's host storage access. The stack cannot set `AZURE_CLIENT_ID` itself:
  the identity is created inside the flex module, and feeding its client id back into that module's
  app settings is a dependency cycle. The credential and the query client are created once per
  worker, not per call.
- Flex Consumption zip deploys flake: `just deploy` pushes with a spaced retry and a remote
  dependency build, and the only verdict that counts is `just smoke` completing a real MCP
  session.

## Security scan exceptions

CI runs a trivy config scan that gates on HIGH and CRITICAL findings. Waivers live in
[`.trivyignore.yaml`](./.trivyignore.yaml), and every waiver is recorded here.

| ID | Where | Justification |
| --- | --- | --- |
| AVD-AZU-0012 | The function's host storage account, inside the composed flex-consumption-function-app module | The host storage must stay reachable: zip deploys arrive from wherever the operator runs `just deploy` (no knowable IP to allow-list) and the Functions platform itself needs the account. Data-plane access is Entra ID via the app's managed identity, the account holds only the function package and host state, and the stack is disposable by design. |
