# Coder workspace on Nutanix AHV: one VM per workspace, inside one Prism Central project.
# Uses the image built by examples/coder-ahv/image/cloud-init.yaml, so nothing is downloaded from the internet at start.
# The VM exists only while the workspace is started. Persistent home is not built yet.
terraform {
  required_providers {
    coder   = { source = "coder/coder" }
    nutanix = { source = "nutanix/nutanix", version = "2.5.1" }
  }
}

variable "nutanix_endpoint" { type = string }
variable "nutanix_api_key" {
  type      = string
  sensitive = true
}
variable "nutanix_insecure" {
  type    = bool
  default = false
}
variable "cluster_ext_id" { type = string }
variable "project_ext_id" { type = string }
variable "image_ext_id" { type = string }
variable "subnet_ext_id" { type = string }
variable "category_ext_id" { type = string }
variable "nai_base_url" { type = string } # OpenAI-compatible base URL on a NAI server
variable "nai_models" { type = string }   # comma-separated NAI endpoint names, first is the default
variable "nai_api_key" {
  type      = string
  sensitive = true
}
variable "nai_ca_pem" { # extra CA certificates, needed when NAI does not send its intermediate
  type    = string
  default = ""
}

provider "nutanix" {
  endpoint = var.nutanix_endpoint
  port     = 9440
  api_key  = var.nutanix_api_key
  insecure = var.nutanix_insecure
}

data "coder_workspace" "me" {}
data "coder_workspace_owner" "me" {}

resource "coder_agent" "main" {
  os   = "linux"
  arch = "amd64"
  display_apps {
    web_terminal           = true
    ssh_helper             = false
    port_forwarding_helper = false
    vscode                 = false
    vscode_insiders        = false
  }
  # Workspace users can read this key, so use one key per team and limit it in NAI.
  env = {
    NAI_BASE_URL        = var.nai_base_url
    NAI_API_KEY         = var.nai_api_key
    NODE_EXTRA_CA_CERTS = "/home/coder/.config/opencode/nai-ca.pem"
  }
  startup_script = <<-EOT
    set -e
    mkdir -p ~/.config/opencode
    echo '${base64encode(var.nai_ca_pem)}' | base64 -d > ~/.config/opencode/nai-ca.pem
    echo '${base64encode(local.opencode_config)}' | base64 -d > ~/.config/opencode/opencode.json
    # OpenCode downloads ripgrep from GitHub if it is missing, and Flow blocks that. code-server ships a copy.
    command -v rg >/dev/null || sudo ln -sf /usr/lib/code-server/lib/vscode/node_modules/@vscode/ripgrep-universal/bin/linux-x64/rg /usr/local/bin/rg
    nohup code-server --auth none --bind-addr 127.0.0.1:13337 >/tmp/code-server.log 2>&1 &
  EOT
}

resource "coder_app" "code_server" {
  agent_id     = coder_agent.main.id
  slug         = "code-server"
  display_name = "VS Code (browser)"
  url          = "http://localhost:13337/?folder=/home/coder"
  icon         = "/icon/code.svg"
  share        = "owner"
  subdomain    = false
  healthcheck {
    url       = "http://localhost:13337/healthz"
    interval  = 5
    threshold = 24
  }
}

locals {
  nai_models = split(",", var.nai_models)
  # {env:...} is read by OpenCode when it starts, so the key is not written to the file.
  opencode_config = jsonencode({
    "$schema"         = "https://opencode.ai/config.json"
    autoupdate        = false
    share             = "disabled"
    enabled_providers = ["nai"]
    model             = "nai/${local.nai_models[0]}"
    provider = {
      nai = {
        npm     = "@ai-sdk/openai-compatible"
        name    = "Nutanix Enterprise AI"
        options = { baseURL = "{env:NAI_BASE_URL}", apiKey = "{env:NAI_API_KEY}" }
        models  = { for m in local.nai_models : m => { name = m, tool_call = true } }
      }
    }
  })
  user_data = <<-EOT
    #cloud-config
    users:
      - name: coder
        shell: /bin/bash
        sudo: ALL=(ALL) NOPASSWD:ALL
    write_files:
      - path: /opt/coder/init
        permissions: "0755"
        encoding: b64
        content: ${base64encode(coder_agent.main.init_script)}
      - path: /opt/coder/env
        permissions: "0600"
        content: |
          CODER_AGENT_TOKEN=${coder_agent.main.token}
      - path: /etc/systemd/system/coder-agent.service
        content: |
          [Unit]
          After=network-online.target
          Wants=network-online.target
          [Service]
          User=coder
          EnvironmentFile=/opt/coder/env
          ExecStart=/opt/coder/init
          Restart=always
          RestartSec=5
          [Install]
          WantedBy=multi-user.target
    runcmd:
      - systemctl daemon-reload
      - systemctl enable --now coder-agent.service
  EOT
}

resource "nutanix_virtual_machine_v2" "workspace" {
  count                = data.coder_workspace.me.start_count
  name                 = "coder-ws-${lower(data.coder_workspace_owner.me.name)}-${lower(data.coder_workspace.me.name)}"
  description          = "Coder workspace ${data.coder_workspace.me.id}"
  num_sockets          = 2
  num_cores_per_socket = 1
  memory_size_bytes    = 4 * pow(1024, 3)
  power_state          = "ON"

  cluster { ext_id = var.cluster_ext_id }
  project { ext_id = var.project_ext_id }
  categories { ext_id = var.category_ext_id } # puts the VM under the Flow policy

  disks {
    disk_address {
      bus_type = "SCSI"
      index    = 0
    }
    backing_info {
      vm_disk {
        disk_size_bytes = 20 * pow(1024, 3)
        data_source {
          reference {
            image_reference { image_ext_id = var.image_ext_id }
          }
        }
      }
    }
  }

  nics {
    nic_network_info {
      virtual_ethernet_nic_network_info {
        nic_type = "NORMAL_NIC"
        subnet { ext_id = var.subnet_ext_id }
      }
    }
  }

  guest_customization {
    config {
      cloud_init {
        cloud_init_script {
          user_data { value = base64encode(local.user_data) }
        }
      }
    }
  }

  # Any cloud-init difference forces a new VM, so ignore it after creation.
  lifecycle {
    ignore_changes = [guest_customization, cd_roms]
  }
}
