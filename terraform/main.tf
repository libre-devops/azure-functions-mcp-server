# The infrastructure for the Libre DevOps remote MCP server: a Flex Consumption function app on
# Python, from the estate's flex-consumption-function-app module: dedicated FC1 plan, keyless
# storage with a deployment container, a user-assigned identity with identity-based host storage,
# all by module default. The MCP endpoint itself is platform-provided (/runtime/webhooks/mcp);
# nothing MCP-specific exists at the ARM layer. Blocks are ordered by dependency, top to bottom.
#
# Two deployment paths, chosen by tfvars alone:
#   Standalone (default): deploy_test_law = true seeds a small Log Analytics workspace, so the
#   run_kql tool has something real to answer the moment the deploy lands.
#   Bring your own workspaces: deploy_test_law = false, workspace_scopes = the ARM resource IDs
#   of the Log Analytics workspaces your agents may query, in any subscription. The server's
#   identity is granted Log Analytics Reader on exactly those, and their workspace GUIDs become
#   the tool's allow-list.
#
# Front door, all off by default so nothing new is billed and existing callers keep working:
# inbound_allow_list (App Service access restrictions), entra_authentication (built-in MCP server
# authorisation in place of the mcp_extension key) and app_insights_id (tool calls logged to an
# Application Insights you already have).
locals {
  location  = lookup(var.regions, var.loc, "uksouth")
  rg_name   = "rg-${var.short}-${var.loc}-${var.env}-mcp-001"
  func_name = "func-${var.short}-${var.loc}-${var.env}-mcp-001"
  law_name  = "law-${var.short}-${var.loc}-${var.env}-mcp-001"

  # Bring-your-own workspaces keyed by lower-cased resource id: reordering workspace_scopes changes
  # nothing, and only a workspace actually added or removed touches its grant.
  byon_workspaces = { for id in var.workspace_scopes : lower(id) => id }

  # The tool-facing allow-list: workspace GUIDs (customer ids), one per workspace the identity is
  # granted on. Values are apply-time-known, which is fine; only for_each keys must be plan-known.
  allowed_workspace_guids = concat(
    var.deploy_test_law ? [module.log_analytics[0].workspace_guids[local.law_name]] : [],
    [for key in sort(keys(local.byon_workspaces)) : data.azapi_resource.byon_workspace[key].output.properties.customerId],
  )

  app_insights_connection_string = var.app_insights_id == null ? null : coalesce(
    var.app_insights_connection_string,
    try(data.azapi_resource.app_insights[0].output.properties.ConnectionString, null),
  )

  # Access restrictions on the main site (the MCP endpoint). Everything not listed is denied once
  # the list is non-empty; an empty list leaves the platform default (allow all) untouched.
  ip_restrictions = [
    for index, rule in var.inbound_allow_list : {
      action      = "Allow"
      name        = rule.name
      priority    = 100 + index
      ip_address  = rule.ip_address
      service_tag = rule.service_tag
    }
  ]

  # Built-in MCP server authorisation (App Service authentication with Entra ID). The protected
  # resource metadata tells MCP clients which scopes to ask for, and the MCP extension's webhook
  # level drops to Anonymous (a host.json override by app setting) so the token, not the system
  # key, is what gets a caller in.
  entra_app_settings = var.entra_authentication == null ? {} : {
    WEBSITE_AUTH_PRM_DEFAULT_WITH_SCOPES                                      = join(",", coalesce(var.entra_authentication.scopes, ["api://${var.entra_authentication.client_id}/user_impersonation"]))
    AzureFunctionsJobHost__extensions__mcp__system__webhookAuthorizationLevel = "Anonymous"
  }

  auth_settings_v2 = var.entra_authentication == null ? null : {
    auth_enabled           = true
    require_authentication = true
    require_https          = true
    unauthenticated_action = "Return401"
    default_provider       = "azureactivedirectory"

    active_directory_v2 = {
      client_id            = var.entra_authentication.client_id
      tenant_auth_endpoint = "https://login.microsoftonline.com/${var.entra_authentication.tenant_id}/v2.0"
      allowed_audiences    = coalesce(var.entra_authentication.allowed_audiences, ["api://${var.entra_authentication.client_id}"])
      allowed_applications = length(var.entra_authentication.allowed_client_application_ids) > 0 ? var.entra_authentication.allowed_client_application_ids : null
    }
  }
}

module "tags" {
  source  = "libre-devops/tags/azurerm"
  version = "~> 4.0"

  cost_centre     = var.cost_centre
  owner           = var.owner
  additional_tags = { Application = "AzureFunctionsMcpServer" }
}

module "rg" {
  source  = "libre-devops/rg/azurerm"
  version = "~> 5.0"

  resource_groups = [{ name = local.rg_name, location = local.location, tags = module.tags.tags }]
}

# A small test workspace so run_kql has something real to answer; module defaults throughout
# (PerGB2018, 90 day retention). Even an empty workspace answers KQL like `print`.
module "log_analytics" {
  count = var.deploy_test_law ? 1 : 0

  source  = "libre-devops/log-analytics-workspace/azurerm"
  version = "~> 5.0"

  resource_group_id = module.rg.ids[local.rg_name]
  location          = local.location
  tags              = module.tags.tags

  log_analytics_workspaces = {
    (local.law_name) = {}
  }
}

# Bring-your-own workspaces are read back by full resource id, so a workspace in another
# subscription works: the ARM resource id is what the caller has and what the grants need, the
# workspace GUID is what the query API and the allow-list need.
data "azapi_resource" "byon_workspace" {
  for_each = local.byon_workspaces

  type                   = "Microsoft.OperationalInsights/workspaces@${var.workspace_api_version}"
  resource_id            = each.value
  response_export_values = ["properties.customerId"]
}

# Read only when the caller gives an Application Insights id without its connection string.
data "azapi_resource" "app_insights" {
  count = var.app_insights_id != null && var.app_insights_connection_string == null ? 1 : 0

  type                   = "Microsoft.Insights/components@${var.app_insights_api_version}"
  resource_id            = var.app_insights_id
  response_export_values = ["properties.ConnectionString"]
}

module "flex_function_app" {
  source  = "libre-devops/flex-consumption-function-app/azurerm"
  version = "~> 5.0"

  resource_group_id = module.rg.ids[local.rg_name]
  location          = local.location
  tags              = module.tags.tags

  function_apps = {
    (local.func_name) = {
      runtime_name    = "python"
      runtime_version = var.python_version

      # Wired only when the caller passes an existing Application Insights; the module then grants
      # the app's identity Monitoring Metrics Publisher on it for Entra ID ingestion.
      app_insights_connection_string       = local.app_insights_connection_string
      app_insights_id                      = var.app_insights_id
      grant_app_insights_metrics_publisher = var.app_insights_id != null

      # The run_kql tool refuses any workspace not on this list, before RBAC even gets a say.
      app_settings = merge(
        {
          ALLOWED_WORKSPACE_IDS          = join(",", local.allowed_workspace_guids)
          RUN_KQL_SERVER_TIMEOUT_SECONDS = tostring(var.query_timeout_seconds)
        },
        local.entra_app_settings,
      )

      site_config = {
        ip_restriction_default_action = length(var.inbound_allow_list) > 0 ? "Deny" : null
        ip_restrictions               = local.ip_restrictions
      }

      auth_settings_v2 = local.auth_settings_v2
    }
  }
}

# Log Analytics Reader is exactly what run_kql needs, nothing more, and only the user-assigned
# identity gets it: run_kql authenticates as that identity (its client id is the host storage
# setting the flex module writes; see src/lib/kql.py), so the system-assigned identity holds no
# grant. The standalone path grants it on the test workspace; the bring-your-own path on each
# workspace in var.workspace_scopes, keyed by lower-cased resource id so the keys stay plan-known
# and independent of list order.
module "role_assignment" {
  source  = "libre-devops/role-assignment/azurerm"
  version = "~> 5.0"

  role_assignments = merge(
    var.deploy_test_law ? {
      test-law-reader-uai = {
        scope                            = module.log_analytics[0].workspace_ids[local.law_name]
        principal_ids                    = [module.flex_function_app.identity_principal_ids[local.func_name].user_assigned]
        role_names                       = ["Log Analytics Reader"]
        principal_type                   = "ServicePrincipal"
        skip_service_principal_aad_check = true
      }
    } : {},
    {
      for key, scope in local.byon_workspaces : "byon-law-reader-${key}" => {
        scope                            = scope
        principal_ids                    = [module.flex_function_app.identity_principal_ids[local.func_name].user_assigned]
        role_names                       = ["Log Analytics Reader"]
        principal_type                   = "ServicePrincipal"
        skip_service_principal_aad_check = true
      }
    }
  )
}

# Earlier releases granted the test workspace to both identities under the label test-law-reader
# (system-assigned at p0, user-assigned at p1). Keep the user-assigned grant rather than recreate
# it; the system-assigned one is destroyed. Bring-your-own grants were keyed by list position, which
# a static moved block cannot follow, so the README gives the terraform state mv for them.
moved {
  from = module.role_assignment.azurerm_role_assignment.this["test-law-reader|r0|p1"]
  to   = module.role_assignment.azurerm_role_assignment.this["test-law-reader-uai|r0|p0"]
}

# Opt-in: the mcp_extension system key, for storing in an API Management named value that a
# passthrough MCP server's policy sends as x-functions-key. listKeys runs at apply, never at plan,
# and the key then lives in the state as a sensitive value. The key only exists once the host has
# started with the MCP extension, so turn this on after the first `just deploy`; to pick up a
# rotated key, run: terraform apply -replace='azapi_resource_action.mcp_extension_key[0]'
resource "azapi_resource_action" "mcp_extension_key" {
  count = var.output_mcp_extension_key ? 1 : 0

  type                             = "Microsoft.Web/sites/host@${var.function_host_api_version}"
  resource_id                      = "${module.flex_function_app.function_app_ids[local.func_name]}/host/default"
  action                           = "listKeys"
  method                           = "POST"
  sensitive_response_export_values = ["systemKeys.mcp_extension"]
}
