output "allowed_workspace_ids" {
  description = "The workspace GUIDs on the run_kql allow-list (the ALLOWED_WORKSPACE_IDS app setting)."
  value       = local.allowed_workspace_guids
}

output "function_app_id" {
  description = "The function app's resource id."
  value       = module.flex_function_app.function_app_ids[local.func_name]
}

output "function_app_name" {
  description = "The function app name, for az deployments and key retrieval."
  value       = local.func_name
}

output "function_hostname" {
  description = "The function app's default hostname (no scheme, for example func-ldo-uks-dev-mcp-001.azurewebsites.net)."
  value       = module.flex_function_app.default_hostnames[local.func_name]
}

output "mcp_endpoint" {
  description = "The MCP server endpoint (Streamable HTTP). With the default key auth, clients also send the mcp_extension system key in the x-functions-key header (just mcp-key prints it); with entra_authentication set, they send an Entra bearer token instead."
  value       = "https://${module.flex_function_app.default_hostnames[local.func_name]}/runtime/webhooks/mcp"
}

output "mcp_extension_key" {
  description = "The mcp_extension system key, read at apply when output_mcp_extension_key is true (null otherwise, or before the host has started once). For an API Management named value that sends it as x-functions-key."
  value       = var.output_mcp_extension_key ? try(azapi_resource_action.mcp_extension_key[0].sensitive_output.systemKeys.mcp_extension, null) : null
  sensitive   = true
}

output "resource_group_name" {
  description = "The resource group holding the stack."
  value       = local.rg_name
}

output "test_law_query" {
  description = "Ready-made run_kql tool arguments against the test workspace; the query answers even on an empty workspace."
  value = var.deploy_test_law ? jsonencode({
    workspace_id = module.log_analytics[0].workspace_guids[local.law_name]
    query        = "print greeting='hello from run_kql'"
  }) : "test law disabled"
}
