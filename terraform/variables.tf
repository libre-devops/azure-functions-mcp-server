variable "app_insights_api_version" {
  description = "api-version for reading Microsoft.Insights/components (only when app_insights_id is set without app_insights_connection_string). A read with no request body, so azapi passes the api-version to ARM as given; ARM rejects one it does not offer."
  type        = string
  default     = "2020-02-02"
  nullable    = false

  validation {
    condition     = can(regex("^[0-9]{4}-[0-9]{2}-[0-9]{2}(-preview)?$", var.app_insights_api_version))
    error_message = "app_insights_api_version must be an Azure api-version such as 2020-02-02."
  }
}

variable "app_insights_connection_string" {
  description = "Optional connection string of the Application Insights in app_insights_id. Leave null to have the stack read it from that resource; set it when the deploying identity cannot read the component. Not a secret by Microsoft's guidance, but it does let anyone send telemetry to the component."
  type        = string
  default     = null

  validation {
    condition     = var.app_insights_connection_string == null || var.app_insights_id != null
    error_message = "app_insights_connection_string needs app_insights_id too: the stack grants the app's identity Monitoring Metrics Publisher on that component, which Entra ID ingestion requires."
  }
}

variable "app_insights_id" {
  description = "Optional resource id of an existing Application Insights component (any subscription). Set it and the function app sends its logs there, tool calls included, with Entra ID ingestion: the app's identity is granted Monitoring Metrics Publisher on it. Null (the default) wires nothing, so no telemetry is ingested or billed."
  type        = string
  default     = null

  validation {
    condition     = var.app_insights_id == null || can(regex("(?i)^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\\.Insights/components/[^/]+$", coalesce(var.app_insights_id, "-")))
    error_message = "app_insights_id must be an Application Insights resource id (/subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.Insights/components/<name>)."
  }
}

variable "cost_centre" {
  description = "Cost centre tag applied to everything. Replace the placeholder with yours."
  type        = string
  default     = "1888/67"
}

variable "deploy_test_law" {
  description = "Deploy a small Log Analytics workspace alongside the function, so the run_kql tool has something real to answer against. Turn off for a production deployment."
  type        = bool
  default     = true
}

variable "entra_authentication" {
  description = <<DESC
Turns on App Service built-in authentication with Microsoft Entra ID for the MCP endpoint, the MCP
server authorisation Microsoft documents for App Service and Functions. Null (the default) keeps the
mcp_extension system key as the gate. When set:

- every request needs a valid Entra token for the app registration; anything else gets a 401;
- WEBSITE_AUTH_PRM_DEFAULT_WITH_SCOPES publishes the protected resource metadata MCP clients read to
  find the scopes;
- the app setting AzureFunctionsJobHost__extensions__mcp__system__webhookAuthorizationLevel =
  Anonymous overrides host.json, so the system key is no longer asked for and the token is the gate.
  `just smoke` and `just mcp-key` speak key auth only.

Create the app registration outside this stack, give it a user_impersonation scope, and
pre-authorise the MCP clients you use (Entra ID has no dynamic client registration). Fields:

- client_id: the app registration's application (client) id.
- tenant_id: the Entra tenant id.
- allowed_client_application_ids: application ids allowed to call, for example your MCP clients or
  the managed identity of an API Management instance in front. Empty leaves the check off, so any
  client that can get a token for the app registration is let in.
- allowed_audiences: token audiences to accept. Defaults to ["api://<client_id>"].
- scopes: scopes published in the protected resource metadata. Defaults to
  ["api://<client_id>/user_impersonation"].
DESC
  type = object({
    client_id                      = string
    tenant_id                      = string
    allowed_client_application_ids = optional(list(string), [])
    allowed_audiences              = optional(list(string))
    scopes                         = optional(list(string))
  })
  default = null

  validation {
    condition = var.entra_authentication == null || alltrue([
      for id in concat(
        [try(var.entra_authentication.client_id, ""), try(var.entra_authentication.tenant_id, "")],
        try(var.entra_authentication.allowed_client_application_ids, []),
      ) : can(regex("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$", id))
    ])
    error_message = "entra_authentication client_id, tenant_id and allowed_client_application_ids must be GUIDs."
  }

  validation {
    condition     = var.entra_authentication == null || (length(coalesce(try(var.entra_authentication.allowed_audiences, null), ["-"])) > 0 && length(coalesce(try(var.entra_authentication.scopes, null), ["-"])) > 0)
    error_message = "entra_authentication allowed_audiences and scopes, when set, must not be empty lists. Leave them null for the defaults."
  }
}

variable "env" {
  description = "Environment code used in resource names."
  type        = string
  default     = "dev"
}

variable "function_host_api_version" {
  description = "api-version for the Microsoft.Web/sites/host listKeys call behind output_mcp_extension_key. A POST with no request body, so azapi passes the api-version to ARM as given; ARM rejects one it does not offer."
  type        = string
  default     = "2024-04-01"
  nullable    = false

  validation {
    condition     = can(regex("^[0-9]{4}-[0-9]{2}-[0-9]{2}(-preview)?$", var.function_host_api_version))
    error_message = "function_host_api_version must be an Azure api-version such as 2024-04-01."
  }
}

variable "inbound_allow_list" {
  description = <<DESC
Sources allowed to reach the MCP endpoint, as App Service access restrictions on the function app's
main site. Empty (the default) leaves the app reachable from anywhere, as before, with the key or
Entra authentication as the gate. Once it lists anything, every other source gets a 403. Each entry
takes a name (up to 32 characters) and exactly one of:

- ip_address: an IPv4 or IPv6 range in CIDR form. For a classic-tier API Management instance in
  front (Developer, Basic, Standard, Premium), its public IP addresses, which stay fixed for the
  life of the instance (the api-management module's public_ip_addresses output).
- service_tag: an Azure service tag, such as AzureFrontDoor.Backend. Not ApiManagement: that tag
  is API Management's management plane, not the addresses its gateway calls backends from. The v2
  tiers have no fixed outbound address; Microsoft's advice is the region's range (for example
  AzureCloud.uksouth), which is broad, so keep the key or Entra auth on as well.

The deployment (SCM) site is not restricted, so `just deploy` works from wherever it runs; it has
its own authentication.
DESC
  type = list(object({
    name        = string
    ip_address  = optional(string)
    service_tag = optional(string)
  }))
  default  = []
  nullable = false

  validation {
    condition     = alltrue([for rule in var.inbound_allow_list : (rule.ip_address == null) != (rule.service_tag == null)])
    error_message = "Each inbound_allow_list entry takes exactly one of ip_address or service_tag."
  }

  validation {
    condition     = alltrue([for rule in var.inbound_allow_list : rule.ip_address == null || can(cidrhost(coalesce(rule.ip_address, "0.0.0.0/32"), 0))])
    error_message = "inbound_allow_list ip_address values must be CIDR ranges, for example 20.0.0.1/32."
  }

  validation {
    condition     = alltrue([for rule in var.inbound_allow_list : length(rule.name) >= 1 && length(rule.name) <= 32])
    error_message = "inbound_allow_list names must be 1 to 32 characters (the App Service limit)."
  }

  validation {
    condition     = alltrue([for rule in var.inbound_allow_list : rule.service_tag == null || lower(coalesce(rule.service_tag, "-")) != "apimanagement"])
    error_message = "The ApiManagement service tag covers API Management's management plane, not its gateway's outbound calls, so it would block the gateway. Use the instance's public IP addresses, or the region's AzureCloud tag for a v2 tier."
  }
}

variable "loc" {
  description = "Outfix: short Azure region code used in resource names."
  type        = string
  default     = "uks"
}

variable "output_mcp_extension_key" {
  description = "Read the mcp_extension system key at apply (azapi listKeys on the host) into the sensitive mcp_extension_key output, for an API Management named value. Off by default: it puts the key in the Terraform state, and the key only exists after the first `just deploy`, so turn it on then."
  type        = bool
  default     = false
  nullable    = false
}

variable "owner" {
  description = "Owner tag applied to everything: the person or team accountable for the deployment. Replace the placeholder with yours."
  type        = string
  default     = "craig@craigthacker.dev"
}

variable "python_version" {
  description = "The Python runtime version for the function app. Check what Flex Consumption offers in your region with: az functionapp list-flexconsumption-runtimes --location <region> --runtime python"
  type        = string
  default     = "3.14"
}

variable "query_timeout_seconds" {
  description = "Server-side timeout for each run_kql query, in seconds (the RUN_KQL_SERVER_TIMEOUT_SECONDS app setting). The Log Analytics API allows 1 to 600 and defaults to 180; 60 keeps a runaway query from holding an agent or an API Management gateway."
  type        = number
  default     = 60
  nullable    = false

  validation {
    condition     = var.query_timeout_seconds >= 1 && var.query_timeout_seconds <= 600 && floor(var.query_timeout_seconds) == var.query_timeout_seconds
    error_message = "query_timeout_seconds must be a whole number from 1 to 600."
  }
}

variable "regions" {
  description = "Map of short region codes to Azure region slugs."
  type        = map(string)
  default = {
    uks = "uksouth"
    ukw = "ukwest"
    eus = "eastus"
    euw = "westeurope"
  }
}

variable "short" {
  description = "Infix: short product code used in resource names."
  type        = string
  default     = "ldo"
}

variable "workspace_api_version" {
  description = "api-version for reading the bring-your-own Microsoft.OperationalInsights/workspaces. A read with no request body, so azapi passes the api-version to ARM as given; ARM rejects one it does not offer."
  type        = string
  default     = "2023-09-01"
  nullable    = false

  validation {
    condition     = can(regex("^[0-9]{4}-[0-9]{2}-[0-9]{2}(-preview)?$", var.workspace_api_version))
    error_message = "workspace_api_version must be an Azure api-version such as 2023-09-01."
  }
}

variable "workspace_scopes" {
  description = "Bring-your-own-workspaces path: ARM resource IDs of the Log Analytics workspaces your agents may query, in any subscription the deploying identity can read. The server's identity is granted Log Analytics Reader on exactly these, and their workspace GUIDs become the run_kql allow-list. Order does not matter. Leave empty on the standalone path."
  type        = list(string)
  default     = []
  nullable    = false

  validation {
    condition     = alltrue([for id in var.workspace_scopes : can(regex("(?i)^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\\.OperationalInsights/workspaces/[^/]+$", id))])
    error_message = "workspace_scopes entries must be Log Analytics workspace resource ids (/subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.OperationalInsights/workspaces/<name>)."
  }

  validation {
    condition     = length(distinct([for id in var.workspace_scopes : lower(id)])) == length(var.workspace_scopes)
    error_message = "workspace_scopes lists a workspace twice (resource ids are not case-sensitive)."
  }
}
