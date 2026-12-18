# Plan-time tests with mocked providers: no cloud, no credentials, nothing deployed.
#   terraform -chdir=terraform init -backend=false && terraform -chdir=terraform test
#
# They pin the grants (one identity, keyed by workspace id), the cross-subscription workspace
# read, the opt-in front door (access restrictions, Entra authentication, Application Insights,
# the host key) and the validations. azapi's embedded schema validation runs even with a mocked
# provider, so a default api-version azapi does not know fails here.

mock_provider "azurerm" {}

mock_provider "azapi" {
  mock_data "azapi_resource" {
    defaults = {
      output = {
        properties = {
          customerId       = "00000000-0000-0000-0000-00000000c0de"
          ConnectionString = "InstrumentationKey=00000000-0000-0000-0000-000000000000;IngestionEndpoint=https://uksouth-1.in.applicationinsights.azure.com/"
        }
      }
    }
  }
}

variables {
  owner = "tests@example.test"
}

run "standalone_grants_only_the_user_assigned_identity" {
  command = plan

  assert {
    condition     = keys(module.role_assignment.role_assignment_ids) == ["test-law-reader-uai|r0|p0"]
    error_message = "The standalone path grants Log Analytics Reader once, to one identity."
  }

  assert {
    condition     = length(local.entra_app_settings) == 0 && local.auth_settings_v2 == null && length(local.ip_restrictions) == 0
    error_message = "Entra authentication and access restrictions are off by default."
  }

  assert {
    condition     = local.app_insights_connection_string == null && length(data.azapi_resource.app_insights) == 0
    error_message = "Nothing is wired to Application Insights by default."
  }

  assert {
    condition     = length(azapi_resource_action.mcp_extension_key) == 0
    error_message = "The host key is not read unless asked for."
  }
}

run "bring_your_own_workspaces_key_by_resource_id" {
  command = plan

  variables {
    deploy_test_law = false
    workspace_scopes = [
      "/subscriptions/22222222-2222-2222-2222-222222222222/resourceGroups/rg-soc/providers/Microsoft.OperationalInsights/workspaces/LAW-Sentinel",
      "/subscriptions/11111111-1111-1111-1111-111111111111/resourceGroups/rg-ops/providers/Microsoft.OperationalInsights/workspaces/law-ops",
    ]
  }

  override_data {
    target = data.azapi_resource.byon_workspace["/subscriptions/22222222-2222-2222-2222-222222222222/resourcegroups/rg-soc/providers/microsoft.operationalinsights/workspaces/law-sentinel"]
    values = { output = { properties = { customerId = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb" } } }
  }

  override_data {
    target = data.azapi_resource.byon_workspace["/subscriptions/11111111-1111-1111-1111-111111111111/resourcegroups/rg-ops/providers/microsoft.operationalinsights/workspaces/law-ops"]
    values = { output = { properties = { customerId = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa" } } }
  }

  assert {
    condition     = data.azapi_resource.byon_workspace["/subscriptions/22222222-2222-2222-2222-222222222222/resourcegroups/rg-soc/providers/microsoft.operationalinsights/workspaces/law-sentinel"].resource_id == "/subscriptions/22222222-2222-2222-2222-222222222222/resourceGroups/rg-soc/providers/Microsoft.OperationalInsights/workspaces/LAW-Sentinel"
    error_message = "A workspace is read by its full resource id, subscription included."
  }

  assert {
    condition     = output.allowed_workspace_ids == ["aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"]
    error_message = "The allow-list holds each workspace's GUID, in a stable order."
  }

  assert {
    condition = keys(module.role_assignment.role_assignment_ids) == [
      "byon-law-reader-/subscriptions/11111111-1111-1111-1111-111111111111/resourcegroups/rg-ops/providers/microsoft.operationalinsights/workspaces/law-ops|r0|p0",
      "byon-law-reader-/subscriptions/22222222-2222-2222-2222-222222222222/resourcegroups/rg-soc/providers/microsoft.operationalinsights/workspaces/law-sentinel|r0|p0",
    ]
    error_message = "Each workspace gets one grant, keyed by its lower-cased resource id rather than its place in the list."
  }
}

run "bring_your_own_workspaces_in_another_order_keep_their_keys" {
  command = plan

  variables {
    deploy_test_law = false
    workspace_scopes = [
      "/subscriptions/11111111-1111-1111-1111-111111111111/resourceGroups/rg-ops/providers/Microsoft.OperationalInsights/workspaces/law-ops",
      "/subscriptions/22222222-2222-2222-2222-222222222222/resourceGroups/rg-soc/providers/Microsoft.OperationalInsights/workspaces/LAW-Sentinel",
    ]
  }

  assert {
    condition = keys(module.role_assignment.role_assignment_ids) == [
      "byon-law-reader-/subscriptions/11111111-1111-1111-1111-111111111111/resourcegroups/rg-ops/providers/microsoft.operationalinsights/workspaces/law-ops|r0|p0",
      "byon-law-reader-/subscriptions/22222222-2222-2222-2222-222222222222/resourcegroups/rg-soc/providers/microsoft.operationalinsights/workspaces/law-sentinel|r0|p0",
    ]
    error_message = "Reordering workspace_scopes leaves every grant key where it was."
  }
}

run "front_door_inputs_wire_through" {
  command = plan

  variables {
    inbound_allow_list = [
      { name = "apim", ip_address = "20.0.0.1/32" },
      { name = "front-door", service_tag = "AzureFrontDoor.Backend" },
    ]
    entra_authentication = {
      client_id                      = "33333333-3333-3333-3333-333333333333"
      tenant_id                      = "44444444-4444-4444-4444-444444444444"
      allowed_client_application_ids = ["55555555-5555-5555-5555-555555555555"]
    }
    app_insights_id          = "/subscriptions/66666666-6666-6666-6666-666666666666/resourceGroups/rg-mon/providers/Microsoft.Insights/components/appi-shared"
    query_timeout_seconds    = 90
    output_mcp_extension_key = true
  }

  assert {
    condition = jsonencode(local.ip_restrictions) == jsonencode([
      { action = "Allow", name = "apim", priority = 100, ip_address = "20.0.0.1/32", service_tag = null },
      { action = "Allow", name = "front-door", priority = 101, ip_address = null, service_tag = "AzureFrontDoor.Backend" },
    ])
    error_message = "Each allow-list entry becomes an Allow rule, in order."
  }

  assert {
    condition = jsonencode(local.entra_app_settings) == jsonencode({
      WEBSITE_AUTH_PRM_DEFAULT_WITH_SCOPES                                      = "api://33333333-3333-3333-3333-333333333333/user_impersonation"
      AzureFunctionsJobHost__extensions__mcp__system__webhookAuthorizationLevel = "Anonymous"
    })
    error_message = "Entra authentication publishes the PRM scopes and drops the key requirement."
  }

  assert {
    condition = (
      local.auth_settings_v2.require_authentication &&
      local.auth_settings_v2.unauthenticated_action == "Return401" &&
      local.auth_settings_v2.active_directory_v2.tenant_auth_endpoint == "https://login.microsoftonline.com/44444444-4444-4444-4444-444444444444/v2.0" &&
      local.auth_settings_v2.active_directory_v2.allowed_audiences == tolist(["api://33333333-3333-3333-3333-333333333333"]) &&
      local.auth_settings_v2.active_directory_v2.allowed_applications == tolist(["55555555-5555-5555-5555-555555555555"])
    )
    error_message = "Entra authentication requires a token for the app registration from an allowed client."
  }

  assert {
    condition     = startswith(local.app_insights_connection_string, "InstrumentationKey=") && data.azapi_resource.app_insights[0].resource_id == var.app_insights_id
    error_message = "With only an Application Insights id, the connection string is read from the component."
  }

  assert {
    condition     = length(azapi_resource_action.mcp_extension_key) == 1 && azapi_resource_action.mcp_extension_key[0].action == "listKeys"
    error_message = "Asking for the host key lists the host keys at apply."
  }
}

run "an_app_insights_connection_string_skips_the_read" {
  command = plan

  variables {
    app_insights_id                = "/subscriptions/66666666-6666-6666-6666-666666666666/resourceGroups/rg-mon/providers/Microsoft.Insights/components/appi-shared"
    app_insights_connection_string = "InstrumentationKey=given"
  }

  assert {
    condition     = local.app_insights_connection_string == "InstrumentationKey=given" && length(data.azapi_resource.app_insights) == 0
    error_message = "A given connection string is used as is."
  }
}

run "rejects_an_allow_list_entry_with_both_kinds" {
  command = plan

  variables {
    inbound_allow_list = [{ name = "x", ip_address = "20.0.0.1/32", service_tag = "AzureCloud" }]
  }

  expect_failures = [var.inbound_allow_list]
}

run "rejects_an_allow_list_address_that_is_not_cidr" {
  command = plan

  variables {
    inbound_allow_list = [{ name = "x", ip_address = "20.0.0.1" }]
  }

  expect_failures = [var.inbound_allow_list]
}

run "rejects_the_api_management_service_tag" {
  command = plan

  variables {
    inbound_allow_list = [{ name = "x", service_tag = "ApiManagement" }]
  }

  expect_failures = [var.inbound_allow_list]
}

run "rejects_entra_ids_that_are_not_guids" {
  command = plan

  variables {
    entra_authentication = { client_id = "api://my-app", tenant_id = "44444444-4444-4444-4444-444444444444" }
  }

  expect_failures = [var.entra_authentication]
}

run "rejects_a_workspace_scope_that_is_not_a_workspace" {
  command = plan

  variables {
    workspace_scopes = ["/subscriptions/1/resourceGroups/rg/providers/Microsoft.Storage/storageAccounts/st"]
  }

  expect_failures = [var.workspace_scopes]
}

run "rejects_a_workspace_listed_twice" {
  command = plan

  variables {
    workspace_scopes = [
      "/subscriptions/1/resourceGroups/rg/providers/Microsoft.OperationalInsights/workspaces/law",
      "/subscriptions/1/resourcegroups/RG/providers/microsoft.operationalinsights/workspaces/LAW",
    ]
  }

  expect_failures = [var.workspace_scopes]
}

run "rejects_a_connection_string_without_an_id" {
  command = plan

  variables {
    app_insights_connection_string = "InstrumentationKey=given"
  }

  expect_failures = [var.app_insights_connection_string]
}

run "rejects_a_timeout_out_of_range" {
  command = plan

  variables {
    query_timeout_seconds = 601
  }

  expect_failures = [var.query_timeout_seconds]
}
