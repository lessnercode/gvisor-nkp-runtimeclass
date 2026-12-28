# Examples

Cleaned copies of the lab manifests, scripts, and Terraform configurations used to test gVisor on NKP and AHV workspaces with Coder.

## Folders

- `nkp-nodepool/`: JSON patch to add a dedicated tainted gVisor worker pool to an NKPCluster (`nodepool.json`), and a read-only precheck pod (`precheck-pod.yaml`) that dumps the merged containerd config before installing gVisor.
- `agent-pod/`: side-by-side normal and gVisor pods (`demo-pods.yaml`), an egress-restricted gVisor pod for OpenCode (`nai-pod.yaml`), and the sample bug-fix script (`run.sh`).
- `coder-ahv/`: AHV workspace setup using Coder on NKP:
  - `image/cloud-init.yaml`: cloud-init to bake code-server and OpenCode into an Ubuntu base image.
  - `platform/`: Terraform for the `coder:workspace` category and per-team Flow Network Security policies.
  - `coder/`: CloudNativePG database (`00-database.yaml`) and Helm values (`values.yaml`) for Coder Community.
  - `workspace-template/`: Coder Terraform template that creates one AHV VM per workspace.

## Order to apply

### gVisor agent pod on NKP

1. Patch your NKPCluster with `nkp-nodepool/nodepool.json` and wait for the new worker node to report Ready.
2. Create namespace `gvisor-demo` and run `nkp-nodepool/precheck-pod.yaml` to check the merged containerd configuration without restarting containerd.
3. Apply `00-namespace.yaml`, `10-installer-daemonset.yaml`, and `20-runtimeclass.yaml` from the repo root after updating the node label and toleration as shown in the root `README.md`.
4. Apply `agent-pod/demo-pods.yaml` to compare a normal pod and a gVisor pod on the dedicated worker.
5. Create ConfigMap `agent-demo` containing `agent-pod/run.sh` and Secret `agent-model` containing `MODEL_URL`, `MODEL_NAME`, and `MODEL_KEY`.
6. Apply `agent-pod/nai-pod.yaml`, copy `opencode` and `rg` into `/tools` inside `agent-nai`, and run `bash /demo/run.sh`.

### Coder AHV workspaces

1. Boot an Ubuntu base VM with `coder-ahv/image/cloud-init.yaml`. After it powers off, save its disk as a Prism Central image.
2. Run Terraform in `coder-ahv/platform/` as a Prism Central administrator with `NUTANIX_USERNAME` and `NUTANIX_PASSWORD` set. Start with `policy_state = "MONITOR"`.
3. Apply `coder-ahv/coder/00-database.yaml` on NKP, then install Coder chart `2.40.4` into namespace `coder` with `coder-ahv/coder/values.yaml`.
4. Push `coder-ahv/workspace-template/` as a Coder template per team with a project-scoped Prism Central API key and NAI variables.
5. Verify workspace creation and traffic, then set `policy_state = "ENFORCE"` in `coder-ahv/platform/`.
6. When tearing down `coder-ahv/platform/` with Nutanix provider 2.5.1, apply with `-var 'teams={}'` first and then run `terraform destroy` so the shared category can be removed.

## What must be filled in

- `nkp-nodepool/nodepool.json`: `<NUTANIX_CLUSTER_NAME>`, `<NKP_NODE_IMAGE_NAME>`, `<NUTANIX_PROJECT_NAME>`, and `<NUTANIX_SUBNET_NAME>`.
- `agent-pod/nai-pod.yaml`: `<NAI_SERVER_IP>` in the NetworkPolicy CIDR, Secret `agent-model` (`MODEL_URL`, `MODEL_NAME`, `MODEL_KEY`), ConfigMap `agent-demo` (`run.sh`), and the `opencode` and `rg` binaries copied to `/tools`. If your NAI server sends an incomplete TLS chain, mount the CA bundle and set `NODE_EXTRA_CA_CERTS`.
- `coder-ahv/platform/terraform.tfvars.example`: copy to `terraform.tfvars` and set `<PRISM_CENTRAL_HOST>`, team `project_ext_id` and `vpc_ext_id` values, allowed destination IPs (`<CODER_IP>`, `<NAI_SERVER_IP>`, `<DNS_IP>`), and `insecure = true` only if Prism Central uses a self-signed certificate.
- `coder-ahv/coder/values.yaml`: `<CODER_HOSTNAME>` in `CODER_ACCESS_URL` and `ingress.host`. Adjust `ingress.className` or `storageClass` in `00-database.yaml` if your cluster differs.
- `coder-ahv/workspace-template/main.tf`: supply all template variables when pushing the template (`nutanix_endpoint`, `nutanix_api_key`, `nutanix_insecure`, `cluster_ext_id`, `project_ext_id`, `image_ext_id`, `subnet_ext_id`, `category_ext_id`, `nai_base_url`, `nai_models`, `nai_api_key`, and optional `nai_ca_pem`).

## Limits

- Tested once, in one lab. The cleaned copies were renamed afterwards and have not been rerun.
- Nutanix does not support gVisor on NKP. The gVisor pod example uses Cilium and Kubernetes NetworkPolicy, not Flow CNI.
- In the lab, Coder's service account used Project Admin to keep setup simple. In production, give it a role limited to workspace VMs and leave Flow policies with the security team. The narrower role was not tested.
- Workspace users can read the NAI key. Stopping a workspace deletes its VM and files.
- Nutanix Terraform provider 2.5.1 failed to add a Flow rule to an existing policy and then showed a clean plan. Check rules in Prism Central after policy updates.
