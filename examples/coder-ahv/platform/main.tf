# Stack 1: platform and security. Run by the platform team with its own state and credentials.
# Auth comes only from NUTANIX_USERNAME and NUTANIX_PASSWORD in the environment.
terraform {
  required_providers {
    nutanix = { source = "nutanix/nutanix", version = "2.5.1" }
  }
}

variable "endpoint" { type = string }
variable "insecure" {
  type    = bool
  default = false
}
variable "teams" {
  type = map(object({ project_ext_id = string, vpc_ext_id = string }))
}
variable "allowed" {
  description = "Destinations a workspace may reach."
  type        = map(object({ ip = string, tcp = list(number), udp = list(number) }))
}
variable "policy_state" {
  type    = string
  default = "MONITOR"
  validation {
    condition     = contains(["MONITOR", "ENFORCE"], var.policy_state)
    error_message = "Use MONITOR or ENFORCE."
  }
}

provider "nutanix" {
  endpoint = var.endpoint
  port     = 9440
  insecure = var.insecure
}

resource "nutanix_category_v2" "workspace" {
  key                  = "coder"
  value                = "workspace"
  description          = "Coder workspaces."
  shared_with_projects = [for t in var.teams : t.project_ext_id]
}

# One policy per team, limited to that team's VPC. No inbound rule: Coder uses the agent's outbound
# connection. PC 7.6 limits found while building this:
# - hit logs are refused on a policy owned by any project except the default one
# - a policy owned by the default project cannot name a VPC that belongs to another project
# - scope ALL_VPC is refused
resource "nutanix_network_security_policy_v2" "workspace" {
  for_each          = var.teams
  name              = "coder-workspace-${each.key}"
  description       = "Coder workspace allow list."
  type              = "APPLICATION"
  state             = var.policy_state
  scope             = "VPC_LIST"
  vpc_reference     = [each.value.vpc_ext_id]
  project_ext_id    = each.value.project_ext_id
  is_hitlog_enabled = false

  dynamic "rules" {
    for_each = var.allowed
    content {
      description = rules.key
      type        = "APPLICATION"
      spec {
        application_rule_spec {
          secured_group_category_references = [nutanix_category_v2.workspace.id]
          dest_subnet {
            value         = rules.value.ip
            prefix_length = 32
          }
          dynamic "tcp_services" {
            for_each = rules.value.tcp
            content {
              start_port = tcp_services.value
              end_port   = tcp_services.value
            }
          }
          dynamic "udp_services" {
            for_each = rules.value.udp
            content {
              start_port = udp_services.value
              end_port   = udp_services.value
            }
          }
        }
      }
    }
  }
  rules {
    description = "No workspace to workspace traffic"
    type        = "INTRA_GROUP"
    spec {
      intra_entity_group_rule_spec {
        secured_group_category_references = [nutanix_category_v2.workspace.id]
        secured_group_action              = "DENY"
      }
    }
  }
}

output "category_ext_id" { value = nutanix_category_v2.workspace.id }
output "policy_ext_ids" { value = { for k, p in nutanix_network_security_policy_v2.workspace : k => p.id } }
