# Bernstein

> A team project from our third year at Epitech, built with Edu. This is a copy of the final version, without the original commit history. The voting app itself was supplied by the school, so `poll-application/` is not included and the build scripts will not run without it. The Kubernetes and Azure setup is our work.

Deploy the **Poll** application to Kubernetes on Azure AKS. One script builds the container images, pushes them to a private registry (Azure Container Registry), and deploys the whole stack.

## Architecture

```text
poll --(RPUSH votes)--> Redis --(BLPOP votes)--> worker --(UPSERT)--> PostgreSQL <--(SELECT)-- result
```

| Component        | Image                                | Kubernetes                                  | Exposed              |
| ---------------- | ------------------------------------ | ------------------------------------------- | -------------------- |
| poll (Flask)     | built from `poll-application/poll`   | Deployment (2-5 pods, HPA)                  | Public IP (port 80)  |
| result (Node.js) | built from `poll-application/result` | Deployment (2-5 pods, HPA)                  | Public IP (port 80)  |
| worker (Java)    | built from `poll-application/worker` | Deployment (2 pods)                         | Internal only        |
| Redis            | `redis:7-alpine`                     | Deployment (1 pod), password from a Secret  | Internal only        |
| PostgreSQL       | `postgres:17`                        | StatefulSet (1 pod) + 5 GiB persistent disk | Internal only        |

Everything is deployed in the `bernstein` namespace. The application code is not included here (see the note at the top).

## Repository layout

```text
.
├── k8s/                        Kubernetes manifests (Kustomize entry point: k8s/kustomization.yaml)
├── scripts/
│   ├── azure.env               Azure configuration: registry, cluster, resource group (no secrets)
│   ├── azure.sh                Create, start, stop or delete the Azure infrastructure
│   ├── build-push.sh           Build the 3 images and push them to the registry
│   ├── deploy.sh               Secrets + build/push + deploy + print the public URLs
│   ├── tags.sh                 Image tag of each app (used by the two scripts above)
│   └── test-zero-downtime.py   Request poll and result continuously and count errors
└── poll-application/           Application source and Dockerfiles (not included here)
```

## Prepare your computer

The scripts are Bash scripts: they run on Linux, or on Windows through WSL. They need Git, Docker, the Azure CLI (`az`), `kubectl`, and Python 3 (only for the zero-downtime test).

### Windows: WSL and Docker Desktop

1. Open PowerShell **as administrator**, run `wsl --install`, then restart the computer. Open **Ubuntu** from the Start menu and choose a user name and a password. **All the next commands are run in this Ubuntu terminal**, and the tools are installed as in [Linux and WSL](#linux-ubuntu--debian-and-wsl).
2. Install [Docker Desktop](https://docs.docker.com/desktop/setup/install/windows-install/) and start it. In Docker Desktop: *Settings → Resources → WSL integration*, enable **Ubuntu**, then *Apply & restart*.

### Linux (Ubuntu / Debian) and WSL

```bash
sudo apt update
sudo apt install -y git curl python3
curl -sL https://aka.ms/InstallAzureCLIDeb | sudo bash   # Azure CLI (az)
sudo az aks install-cli                                   # kubectl
```

On native Linux only (not WSL, which uses Docker Desktop), install Docker and allow your user to run it without `sudo`:

```bash
curl -fsSL https://get.docker.com | sudo sh
sudo usermod -aG docker "$USER"      # then log out and log back in
```

### Check the tools

```bash
git --version
docker run --rm hello-world      # Docker must be running (Windows: open Docker Desktop)
az version
kubectl version --client
python3 --version
```

### Get the code

On Windows, clone in the Ubuntu home directory (`cd ~`), not in `/mnt/c/...`: builds are much faster there.

```bash
git clone https://github.com/Keegs-Baldwin/bernstein.git bernstein
cd bernstein
```

The SSH URL needs an SSH key on your GitHub account; otherwise use `https://github.com/Keegs-Baldwin/bernstein.git`. All the next commands are run from the root of this folder.

## Deployment from scratch

You need an AKS cluster and an Azure Container Registry: use yours, or create them in step 2.

### 1. Azure credentials

The Azure credentials are **not** in the repository. You need an Azure account with a subscription (Epitech students: activate [Azure for Students](https://azure.microsoft.com/free/students/) with the school account, no credit card needed). Sign in:

```bash
az login                      # or: az login --use-device-code (WSL / no browser)
az account list -o table      # the "SubscriptionId" column
az account set --subscription <subscription-id>
az account show -o table
```

Your account needs to be allowed to push to the registry and to read the cluster credentials (for example the **Contributor** role on the resource group).

### 2. Cluster and registry

Set the names of **your** Azure resources in [`scripts/azure.env`](scripts/azure.env):

```bash
AZ_ACR_NAME=<your-registry-name>       # without .azurecr.io
AZ_RESOURCE_GROUP=<your-resource-group>
AZ_AKS_NAME=<your-cluster-name>
```

**Option A — you already have an AKS cluster (ready-to-use):**

```bash
# Create a private registry if you don't have one (globally unique name)
az acr create -n <your-registry-name> -g <your-resource-group> --sku Basic

# Allow the cluster to pull from the private registry (managed identity, no password).
# This creates a role assignment: it needs the Owner role (Contributor is not enough).
az aks update -g <your-resource-group> -n <your-cluster-name> --attach-acr <your-registry-name>

# Point kubectl at the cluster
./scripts/azure.sh credentials
kubectl get nodes
```

**Option B — create everything** (resource group, registry, 2-3 node cluster) with the values of `azure.env`:

```bash
./scripts/azure.sh up
```

> Azure for Students subscriptions only allow some regions and VM sizes: see the comments in `azure.env`.

### 3. Passwords (`POSTGRES_PASSWORD` and `REDIS_PASSWORD`)

The passwords are **not** in the repository. `deploy.sh` reads them from the environment, or from a `.env` file at the root of the repository (ignored by git). Exported variables take precedence over `.env`.

Either export them:

```bash
read -rsp "PostgreSQL password: " POSTGRES_PASSWORD; echo
read -rsp "Redis password: " REDIS_PASSWORD; echo
export POSTGRES_PASSWORD REDIS_PASSWORD
```

or create `.env`:

```bash
POSTGRES_PASSWORD=<strong-password>
REDIS_PASSWORD=<another-strong-password>
```

`deploy.sh` stores them in the Kubernetes Secrets `postgres-secret` and `redis-secret`. Use **the same values for every deployment**: PostgreSQL keeps its password inside its database after the first start, so `deploy.sh` refuses to change an existing Secret (see [Changing a password](#changing-a-password)).

### 4. Deploy

```bash
./scripts/deploy.sh
```

It creates the namespace and the Secrets, builds and pushes the 3 images, applies the manifests, waits for the rollouts, and prints the public URLs:

```text
poll: http://<poll-ip>/
result: http://<result-ip>/
```

On a new cluster, Azure needs 1-2 minutes to assign the public IPs; the script waits for them.

Vote on the poll page and check the result page. To check the state of the deployment:

```bash
kubectl get pods,services,hpa,pvc -n bernstein
kubectl logs deployment/worker -n bernstein --tail=50
```

## Update without downtime

Change the code of an application, then run `deploy.sh` again. Committing is not needed: each image tag is the last commit of its application folder, plus `-dirty-<timestamp>` when the folder has uncommitted changes. Only the changed application gets a new tag, so only its pods are replaced, one at a time (rolling update).

To show that there is no downtime, use two terminals:

```bash
# Terminal 1: request poll and result continuously
python3 scripts/test-zero-downtime.py --watch

# Terminal 2: deploy the change
./scripts/deploy.sh
```

When `deploy.sh` has finished, press `Ctrl+C` in terminal 1: it prints the number of requests and errors (`RESULT: PASS` if there was no error).

Without `--watch`, the test restarts poll and result itself (`kubectl rollout restart`) while requesting them.

## Rollback

```bash
kubectl rollout history deployment/poll -n bernstein
kubectl rollout undo deployment/poll -n bernstein      # or result / worker
```

## Changing a password

1. Change it inside PostgreSQL (Redis reads it at startup, nothing to do there):
   ```bash
   kubectl exec -n bernstein postgres-0 -- psql -U postgres -c "ALTER USER postgres PASSWORD '<new-password>';"
   ```
2. Delete the old Secrets, set the new values (environment or `.env`) and deploy:
   ```bash
   kubectl delete secret postgres-secret redis-secret -n bernstein
   ./scripts/deploy.sh
   ```
3. Restart the pods so that they read the new Secrets:
   ```bash
   kubectl rollout restart deployment/redis deployment/poll deployment/worker deployment/result -n bernstein
   ```

## Costs

Stop the cluster when it is not used (stopped nodes are not billed):

```bash
./scripts/azure.sh stop      # and ./scripts/azure.sh start
./scripts/azure.sh status
```

## Cleanup

```bash
kubectl delete namespace bernstein      # removes the application, including the PostgreSQL disk (votes are lost)
./scripts/azure.sh down                 # deletes the whole resource group (cluster and registry)
```
