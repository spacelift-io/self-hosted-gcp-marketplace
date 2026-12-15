# Spacelift Self-Hosted on Google Cloud Marketplace: user guide

- [Overview](#overview)
- [One-time setup](#one-time-setup)
- [Installation](#installation)
- [Basic usage](#basic-usage)
- [Back up and restore](#back-up-and-restore)
- [Upgrade](#upgrade)
- [Scaling](#scaling)
- [Deletion](#deletion)
- [Troubleshooting](#troubleshooting)

## Overview

[Spacelift](https://spacelift.io) is an infrastructure orchestration platform for Terraform, OpenTofu, Pulumi, CloudFormation, Kubernetes and Ansible. Spacelift Self-Hosted is the edition that runs in your own cloud account.

This listing installs Spacelift Self-Hosted into a GKE cluster in your Google Cloud project: [Spacelift Self-Hosted on Google Cloud Marketplace](https://console.cloud.google.com/marketplace/product/spacelift-public/spacelift-gcp-kubernetes-byol).

**Bring your own license.** The listing is free on Marketplace. You buy the license from Spacelift, and with it you get the credentials for the Spacelift container registry. To get a license, contact [Spacelift](https://spacelift.io/contact).

### What gets deployed

The install puts Spacelift into your GKE cluster. The cloud resources around it come from the Spacelift Terraform module, which you run once before the install.

| Part | What it is | Where it runs |
| --- | --- | --- |
| **Server** | The web UI, the API, and the connection point for workers. 3 replicas. | GKE cluster |
| **Drain** | Runs background jobs: webhooks, scheduled tasks, notifications. 3 replicas. | GKE cluster |
| **Load balancer** | Serves Spacelift over HTTPS on IPv4 and IPv6, with a Let's Encrypt certificate. | Google Cloud, from two Ingresses in the cluster |
| **Database** | Cloud SQL for PostgreSQL. Holds accounts, stacks, runs and settings. | Google Cloud, from the Terraform module |
| **Storage** | Cloud Storage buckets for state files, run logs, modules and uploads. | Google Cloud, from the Terraform module |
| **Identity** | A Google service account that Spacelift uses to reach the database and the buckets, with no keys (Workload Identity). | Google Cloud, from the Terraform module |
| **Workers** | Run your stacks. Installed separately after Spacelift, see [Workers](#workers). | The same cluster, see [Workers](#workers) |

After the install, Spacelift is available at `https://<your domain>`.

You can install the app in two ways: from the Marketplace page in the Google Cloud console, or from the command line with Helm. Both need the one-time setup first.

## One-time setup

### Before you start

**Tools:**

- [Google Cloud CLI](https://cloud.google.com/sdk/docs/install) with the `gke-gcloud-auth-plugin` component.
- [kubectl](https://kubernetes.io/docs/tasks/tools/).
- [Helm](https://helm.sh/docs/intro/install/) 4.1 or later.
- [OpenTofu](https://opentofu.org/) or [Terraform](https://developer.hashicorp.com/terraform). The commands below use `tofu`; with Terraform, use `terraform` instead.

**Access to Google Cloud:**

- The Owner role in the project: the module creates service accounts and IAM bindings, the network, the cluster, the database and the buckets.
- Sign in with `gcloud auth login`, and with `gcloud auth application-default login` for OpenTofu or Terraform.

**From Spacelift:**

- The license.
- The username and password for the Spacelift container registry.

### Step 1: Generate the encryption key

Spacelift encrypts sensitive data in the database with an RSA key. Generate one as described in [RSA encryption](https://docs.spacelift.io/self-hosted/latest/installing-spacelift/reference-architecture/reference/encryption#rsa), and keep its base64-encoded value.

Store the key safely. Without it, the data in the database can't be read, also after a restore from a backup.

### Step 2: Choose your settings

Pick these values once. The Terraform module gets them in step 3, and the later steps use them too:

```shell
export PROJECT="my-project"                 # your Google Cloud project
export REGION="europe-west3"                # where the cluster and the database run
export DOMAIN="spacelift.example.com"       # the domain for Spacelift, without https://
export NAMESPACE="spacelift"                # the Kubernetes namespace for Spacelift
export SERVICE_ACCOUNT="spacelift-backend"  # the Kubernetes service account Spacelift runs under
```

Run the commands of the next steps in the same terminal, so these variables are set.

### Step 3: Create the cloud resources

Run the [Spacelift Terraform module for GCP](https://github.com/spacelift-io/terraform-google-spacelift-selfhosted), version 3.3.0 or later. This command writes a `main.tf` with the settings from step 2:

```shell
cat > main.tf <<EOF
provider "google" {
  project = "${PROJECT}"
  region  = "${REGION}"
}

module "spacelift" {
  source  = "spacelift-io/spacelift-selfhosted/google"
  version = "~> 3.3"

  project        = "${PROJECT}"
  region         = "${REGION}"
  website_domain = "${DOMAIN}"

  # The database: Cloud SQL for PostgreSQL 17, 2 vCPUs and 7.5 GB of memory.
  database_version = "POSTGRES_17"
  database_tier    = "db-custom-2-7680"

  # Spacelift runs in this namespace, under this service account (step 6).
  k8s_namespace            = "${NAMESPACE}"
  app_service_account_name = "${SERVICE_ACCOUNT}"

  # The images come from oci.spacelift.io, so no Artifact Registry is needed.
  create_container_registry = false
}

output "spacelift" {
  value     = module.spacelift
  sensitive = true
}
EOF
```

```shell
tofu init
tofu apply
```

Decide the domain before the first `apply`: the module uses it in the CORS settings of the uploads bucket.

Good to know before you run it:

- The module enables these Google APIs in the project and leaves them on after `tofu destroy`: Cloud SQL Admin, Cloud SQL, Service Networking, Kubernetes Engine, Compute Engine, Artifact Registry. It also turns on Data Access audit logs for Cloud Storage in the whole project, which replaces your existing audit log settings for Cloud Storage and can add logging costs. Read the plan before you apply it.
- The cluster must reach `oci.spacelift.io` over HTTPS to pull the Spacelift images. Allow it if you limit outbound traffic.
- To use your own VPC network, set `enable_network = false` and pass `network` and `subnetwork`. The subnetwork needs two secondary ranges, services first and pods second, and must be dual-stack (`stack_type = "IPV4_IPV6"`, `ipv6_access_type = "EXTERNAL"`) for the IPv6 Ingress.

The steps below use these outputs of the module:

| Output | Used for |
| --- | --- |
| `gke_cluster_name`, `region`, `project` | connecting to the cluster |
| `gke_public_v4_address`, `gke_public_v6_address` | DNS records |
| `gke_public_v4_name`, `gke_public_v6_name` | install form: IP address names |
| `backend_service_account_email` | Kubernetes service account, database user |
| `db_connection_name`, `db_database_name`, `db_root_password` | database grants, install form |
| `db_instance_name` | database backups |
| `*_bucket` (11 outputs) | install form: bucket names |

Give `kubectl` access to the new cluster. The next steps run commands against it:

```shell
gcloud container clusters get-credentials <gke_cluster_name> --region "$REGION" --project "$PROJECT"
```

The command adds the cluster to `~/.kube/config` and makes it the current context: `kubectl config current-context` prints `gke_<project>_<region>_<gke_cluster_name>`.

### Step 4: Add the DNS records

Point the domain at the two static IP addresses:

```zone
<your domain>  3600  IN  A     <gke_public_v4_address>
<your domain>  3600  IN  AAAA  <gke_public_v6_address>
```

### Step 5: Grant the database rights

Spacelift creates its own tables when it starts, so its database user needs extra rights. Only the database admin can give them. Do it once: sign in as the admin user `postgres`, with the password from the output `db_root_password`, and run the statements below.

The database user is the output `backend_service_account_email` without the `.gserviceaccount.com` ending, for example `spacelift-backend@my-project.iam`.

In the Cloud console, open the Cloud SQL instance, then **Cloud SQL Studio**. Sign in to the `postgres` database as `postgres` and run:

```sql
ALTER USER "<database user>" CREATEROLE;
GRANT ALL PRIVILEGES ON DATABASE "<db_database_name>" TO "<database user>";
```

Then switch to the `<db_database_name>` database and run:

```sql
GRANT ALL ON SCHEMA public TO "<database user>";
```

You can also run the same statements with [`cloud-sql-proxy`](https://cloud.google.com/sql/docs/postgres/connect-instance-auth-proxy) and `psql`.

### Step 6: Create the namespace and the service account

Spacelift runs under a Kubernetes service account that you create. You link it to the Google service account from step 3, so Spacelift can reach Cloud SQL and the buckets without keys ([Workload Identity](https://cloud.google.com/kubernetes-engine/docs/how-to/workload-identity)).

It uses the names from step 2, which the Terraform module also got.

```shell
kubectl create namespace "$NAMESPACE"
kubectl create serviceaccount "$SERVICE_ACCOUNT" --namespace "$NAMESPACE"
kubectl annotate serviceaccount "$SERVICE_ACCOUNT" --namespace "$NAMESPACE" \
  iam.gke.io/gcp-service-account=<backend_service_account_email>
```

### Step 7: Set up the TLS certificate

The app gets its TLS certificate from [cert-manager](https://cert-manager.io/) and Let's Encrypt.

> [!NOTE]
> To use your own certificate instead, skip 7.1 and 7.2: create the TLS Secret `cert` in the namespace from step 6, as described in [TLS](#tls).

#### 7.1 Install cert-manager

If cert-manager is not in the cluster yet, install it:

```shell
helm repo add jetstack https://charts.jetstack.io --force-update
helm upgrade --install cert-manager jetstack/cert-manager \
  --namespace cert-manager --create-namespace \
  --version v1.19.2 \
  --set crds.enabled=true \
  --set global.leaderElection.namespace=cert-manager
```

The first install can take a few minutes while Autopilot adds nodes.

#### 7.2 Create the ClusterIssuer

The ClusterIssuer tells cert-manager to get certificates from Let's Encrypt. The install form uses the name `letsencrypt-prod` by default:

```shell
kubectl apply -f - <<EOF
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: letsencrypt-prod
spec:
  acme:
    server: https://acme-v02.api.letsencrypt.org/directory
    privateKeySecretRef:
      name: letsencrypt-prod-account-key
    solvers:
      - http01:
          ingress: {}
EOF
```

### Step 8: Install the Application CRD (command-line install only)

The app is described by an [Application](https://github.com/kubernetes-sigs/application) resource, which the GKE console shows on the **Applications** page. A Marketplace install adds its CustomResourceDefinition to the cluster. For a command-line install, add it yourself:

```shell
kubectl apply -f https://raw.githubusercontent.com/GoogleCloudPlatform/marketplace-k8s-app-tools/master/crd/app-crd.yaml
```

### Step 9: Check everything

Check each item before you click **Deploy** or run `helm install`.

- [ ] You have the license and the `oci.spacelift.io` username and password from Spacelift.
- [ ] You have the base64-encoded RSA encryption key, and a copy of it is stored safely.
- [ ] `tofu apply` of the Terraform module finished, and `kubectl` points at its cluster:

  ```shell
  kubectl cluster-info
  ```

- [ ] The domain resolves to the two static IP addresses:

  ```shell
  dig +short A "$DOMAIN"
  dig +short AAAA "$DOMAIN"
  ```

- [ ] The database grants are done (three statements, the last one in the `<db_database_name>` database).
- [ ] The namespace and the annotated service account exist:

  ```shell
  kubectl get serviceaccount "$SERVICE_ACCOUNT" --namespace "$NAMESPACE" \
    --output jsonpath='{.metadata.annotations.iam\.gke\.io/gcp-service-account}'
  ```

  It prints the output `backend_service_account_email`.
- [ ] With Let's Encrypt: cert-manager runs, and the ClusterIssuer is ready:

  ```shell
  kubectl get pods --namespace cert-manager
  kubectl get clusterissuer letsencrypt-prod
  ```

  With your own certificate: the Secret `cert` exists:

  ```shell
  kubectl get secret cert --namespace "$NAMESPACE"
  ```
- [ ] Command-line install only: the Application CRD is installed (`kubectl get crd applications.app.k8s.io`).

## Installation

Install the app in one of two ways: [from the Google Cloud console](#option-1-install-from-the-google-cloud-console) or [from the command line](#option-2-install-from-the-command-line).

### The values

The table lists the values the install needs. The first column is the field of the install form in the console, the second is where the value goes on the command line: a key in the Helm values file, or a key in a Secret you create in [option 2](#option-2-install-from-the-command-line), step 2. The third says where to get the value.

To see the Terraform outputs, run `tofu output -json spacelift` in the module's directory.

| Form field | Values key or Secret | Where to get it |
| --- | --- | --- |
| Kubernetes service account | `spacelift.serviceAccount.name` | `SERVICE_ACCOUNT` from step 2 |
| Spacelift license | Secret `spacelift-credentials`, key `LICENSE_TOKEN` | the license you got from Spacelift |
| Registry username | pull secret `spacelift-registry` | the username for the Spacelift container registry, from Spacelift |
| Registry password | pull secret `spacelift-registry` | the password for the Spacelift container registry, from Spacelift |
| Spacelift domain | `spacelift.shared.serverHostname` | `DOMAIN` from step 2, without `https://` |
| Encryption key | Secret `spacelift-credentials`, key `ENCRYPTION_RSA_PRIVATE_KEY` | the base64-encoded RSA key from step 1 |
| Cloud SQL connection name | `spacelift.cloudSqlProxy.dbConnectionName` | Terraform output `db_connection_name` from step 3 |
| Database name | `database.name` | Terraform output `db_database_name` from step 3 |
| Database user | `database.user` | Terraform output `backend_service_account_email` from step 3 (the full email works) |
| Bucket for deliveries | `storage.buckets.deliveries` | Terraform output `deliveries_bucket` from step 3 |
| Bucket for large queue messages | `storage.buckets.largeQueueMessages` | Terraform output `large_queue_messages_bucket` from step 3 |
| Bucket for metadata | `storage.buckets.metadata` | Terraform output `metadata_bucket` from step 3 |
| Bucket for modules | `storage.buckets.modules` | Terraform output `modules_bucket` from step 3 |
| Bucket for policy inputs | `storage.buckets.policyInputs` | Terraform output `policy_inputs_bucket` from step 3 |
| Bucket for run logs | `storage.buckets.runLogs` | Terraform output `run_logs_bucket` from step 3 |
| Bucket for run observability | `storage.buckets.runObservability` | Terraform output `run_observability_bucket` from step 3 |
| Bucket for states | `storage.buckets.states` | Terraform output `states_bucket` from step 3 |
| Bucket for uploads | `storage.buckets.uploads` | Terraform output `uploads_bucket` from step 3 |
| Bucket for user-uploaded workspaces | `storage.buckets.userUploadedWorkspaces` | Terraform output `user_uploaded_workspaces_bucket` from step 3 |
| Bucket for workspaces | `storage.buckets.workspace` | Terraform output `workspace_bucket` from step 3 |
| IPv4 address name | `ingress.ipv4AddressName` | Terraform output `gke_public_v4_name` from step 3 |
| IPv6 address name | `ingress.ipv6AddressName` | Terraform output `gke_public_v6_name` from step 3 |
| cert-manager ClusterIssuer | `ingress.clusterIssuer` | with Let's Encrypt: the ClusterIssuer from step 7 (`letsencrypt-prod`); with your own certificate: clear the field, which is `letsencrypt-prod` by default, see [TLS](#tls) |
| Admin username | Secret `spacelift-credentials`, key `ADMIN_USERNAME` | a username you choose, for the [first sign-in](#first-sign-in) |
| Admin password | Secret `spacelift-credentials`, key `ADMIN_PASSWORD` | a password you choose for that user |

### Option 1: Install from the Google Cloud console

1. Open the listing and click **Get started**, then **Deploy**.
2. Enter an app name, for example `spacelift`, and keep it: the [Upgrade](#upgrade) and [Deletion](#deletion) commands use it as `<app name>`. Pick the cluster from step 3 and the namespace `NAMESPACE` from step 2.
3. For the service account, pick the existing `SERVICE_ACCOUNT` from step 2.
4. Fill in the other fields from the table above, and click **Deploy**.

Marketplace runs an installer Job, `<app name>-deployer`, in the namespace. It installs the app with Helm, so the app is a Helm release named after the app. The Job waits until the Spacelift pods are ready and then marks the app as ready. If the pods don't start in about 10 minutes, it marks the app as failed and its log says why:

```shell
kubectl logs --namespace "$NAMESPACE" job/<app name>-deployer
```

### Option 2: Install from the command line

1. Get the chart of the version you want to install:

   ```shell
   git clone --branch <version> https://github.com/spacelift-io/self-hosted-gcp-marketplace
   cd self-hosted-gcp-marketplace
   helm repo add spacelift https://downloads.spacelift.io/helm
   helm dependency build deployer/chart/spacelift-mp
   ```

2. Create two Secrets in the namespace `NAMESPACE`, for example with your secret manager. The license, the encryption key, the admin login and the registry password go only into them, not into the values file:

   - `spacelift-credentials`, with the keys `LICENSE_TOKEN` (the license), `ENCRYPTION_RSA_PRIVATE_KEY` (the base64-encoded RSA key from step 1), `ADMIN_USERNAME` and `ADMIN_PASSWORD` (a username and password you choose for the [first sign-in](#first-sign-in));
   - `spacelift-registry`, an image pull secret for `oci.spacelift.io` with the registry username and password.

   With `kubectl`, for example. These commands leave the values in your shell history:

   ```shell
   kubectl create secret generic spacelift-credentials --namespace "$NAMESPACE" \
     --from-literal=LICENSE_TOKEN=<license> \
     --from-literal=ENCRYPTION_RSA_PRIVATE_KEY=<base64-encoded RSA key> \
     --from-literal=ADMIN_USERNAME=<admin username> \
     --from-literal=ADMIN_PASSWORD=<admin password>
   kubectl create secret docker-registry spacelift-registry --namespace "$NAMESPACE" \
     --docker-server=oci.spacelift.io \
     --docker-username=<registry username> \
     --docker-password=<registry password>
   ```

   To use other names, set them in `spacelift.shared.imagePullSecrets` for the pull secret, and in `spacelift.server.envFrom` and `spacelift.drain.envFrom` for `spacelift-credentials`.

3. Write the other values into `values.yaml`, with the keys from the table above. The file holds no secrets, so you can keep it in git:

   ```yaml
   spacelift:
     serviceAccount:
       name: <service account>
     shared:
       serverHostname: <domain>
     cloudSqlProxy:
       dbConnectionName: <db_connection_name>
   database:
     name: <db_database_name>
     user: <backend_service_account_email>
   storage:
     buckets:
       deliveries: <deliveries_bucket>
       largeQueueMessages: <large_queue_messages_bucket>
       metadata: <metadata_bucket>
       modules: <modules_bucket>
       policyInputs: <policy_inputs_bucket>
       runLogs: <run_logs_bucket>
       runObservability: <run_observability_bucket>
       states: <states_bucket>
       uploads: <uploads_bucket>
       userUploadedWorkspaces: <user_uploaded_workspaces_bucket>
       workspace: <workspace_bucket>
   ingress:
     ipv4AddressName: <gke_public_v4_name>
     ipv6AddressName: <gke_public_v6_name>
     clusterIssuer: letsencrypt-prod  # "" with your own certificate
   ```

4. Install:

   ```shell
   helm install spacelift deployer/chart/spacelift-mp \
     --namespace "$NAMESPACE" \
     --values values.yaml \
     --wait --timeout 15m
   ```

   The app name is `spacelift`, the name of the Helm release.

Helm doesn't manage the two Secrets from step 2. To change a value, change it in the Secret, then restart the server and the drain:

```shell
kubectl rollout restart deployment/<app name>-server deployment/<app name>-drain --namespace <namespace>
```

### After the install

- The pods are ready in about 2 minutes.
- The load balancer and the certificate take up to 10 minutes. Until then the domain can answer with a 404 or an invalid certificate, and IPv4 and IPv6 can switch to the real certificate a few minutes apart.
- The app shows on the **Kubernetes Engine > Applications** page of the console, with its parts: the server and drain Deployments, the Services, the Ingresses and the Secrets.

## Basic usage

### First sign-in

1. Open `https://<domain>/admin-login` and sign in with the admin username and password from the install. More in [Logging in using admin credentials](https://docs.spacelift.io/self-hosted/latest/installing-spacelift/reference-architecture/guides/first-setup#logging-in-using-admin-credentials).
2. Enter the name of your Spacelift account.

Optional: set up [single sign-on](https://docs.spacelift.io/self-hosted/latest/integrations/single-sign-on), so your team signs in with your identity provider.

Optional, after SSO works: remove the admin login. If you installed from the console, set `admin.username` and `admin.password` to empty values with a [Helm upgrade](#upgrade) of the same version. If you installed from the command line, remove the keys `ADMIN_USERNAME` and `ADMIN_PASSWORD` from the Secret `spacelift-credentials`. It takes effect after the server restarts:

```shell
kubectl rollout restart deployment/<app name>-server --namespace <namespace>
```

### Workers

Spacelift runs your stacks on workers, which you install separately. A stack can't run until a worker pool exists. Install the worker pool controller and a worker pool in the same cluster, in their own namespace, as described in [Deploying to GKE: Create a worker pool](https://docs.spacelift.io/self-hosted/latest/installing-spacelift/reference-architecture/guides/deploying-to-gke#create-a-worker-pool).

In the `WorkerPool` resource, set `spec.pollCommsURL: https://<domain>`. Without it, the workers connect to Spacelift SaaS, get `401 unauthorized`, and no run starts.

### TLS

The certificate comes from the ClusterIssuer named in the install and renews by itself.

To use your own certificate instead, for example one from your company's certificate authority:

1. Clear the **cert-manager ClusterIssuer** field, which is `letsencrypt-prod` by default (`ingress.clusterIssuer: ""`).
2. Before the install, put the certificate and its key into a TLS Secret named `cert` in the app's namespace:

   ```shell
   kubectl create secret tls cert --namespace "$NAMESPACE" \
     --cert=<certificate file> --key=<key file>
   ```

The certificate must cover the Spacelift domain. You renew it yourself: replace the Secret before it expires.

If your certificate authority is private, Spacelift and the workers must trust it. The same goes for other systems Spacelift calls with such certificates, for example a self-hosted VCS.

- Spacelift: add the authority's certificate in PEM format to the `additionalRootCAs` list, one item per authority. At the install, add it to `values.yaml`. Later, with a [Helm upgrade](#upgrade):

  ```shell
  helm upgrade <app name> deployer/chart/spacelift-mp \
    --namespace <namespace> \
    --reset-then-reuse-values \
    --force-conflicts \
    --set-file 'additionalRootCAs[0]=<CA certificate file>'
  ```

  `[0]` replaces the first item of the list. To add one more authority, use the next number, for example `[1]`.

  Spacelift reads the certificates when it starts, and this upgrade doesn't restart it. Restart the server and the drain:

  ```shell
  kubectl rollout restart deployment/<app name>-server deployment/<app name>-drain --namespace <namespace>
  ```

- Workers: see [Supply custom certificates to worker pools](https://docs.spacelift.io/self-hosted/latest/concepts/worker-pools/kubernetes-workers#supply-custom-certificates-to-worker-pools).

## Back up and restore

Spacelift keeps its state in Cloud SQL and in the Cloud Storage buckets. The cluster itself holds nothing that a reinstall can't recreate.

- **Database:** the Terraform module turns on daily automated backups and point-in-time recovery for the last 7 days. Also take an on-demand backup before every upgrade, with the Terraform output `db_instance_name` from step 3:

  ```shell
  gcloud sql backups create --instance <db_instance_name> --project <project>
  ```

  To restore, see [Restoring an instance](https://cloud.google.com/sql/docs/postgres/backup-recovery/restoring).

- **Buckets:** copy them with [Storage Transfer Service](https://cloud.google.com/storage-transfer/docs/overview) or `gcloud storage cp --recursive`. The state files are in the `states` bucket.
- **Encryption key:** keep a copy. A restored database is useless without it.

After a restore, install the app again with the same values: it uses the existing data.

## Upgrade

In the commands of this and the next sections:

- `<namespace>` is the namespace from step 2.
- `<app name>` is the name of the Helm release. With option 1, it's the app name you entered in the install form. With option 2, it's `spacelift`, the name in the `helm install` command.

Each version of this listing installs one Spacelift Self-Hosted version. The new versions and their release notes are in the [Self-Hosted changelog](https://docs.spacelift.io/self-hosted/latest/installing-spacelift/changelog).

The console has no upgrade button: upgrade from the command line, also if you installed from the console. To move to a newer version:

1. Point `kubectl` and `helm` at the cluster: run the `gcloud container clusters get-credentials` command from step 3.
2. Take a database backup (see [Back up and restore](#back-up-and-restore)).
3. Get the chart of the new version:

   ```shell
   git clone --branch <new version> https://github.com/spacelift-io/self-hosted-gcp-marketplace spacelift-<new version>
   cd spacelift-<new version>
   helm repo add spacelift https://downloads.spacelift.io/helm
   helm dependency build deployer/chart/spacelift-mp
   ```

4. Upgrade the Helm release:

   ```shell
   helm upgrade <app name> deployer/chart/spacelift-mp \
     --namespace <namespace> \
     --reset-then-reuse-values \
     --force-conflicts \
     --wait --timeout 15m
   ```

   `--reset-then-reuse-values` keeps the values from the install and takes everything else from the new chart. Don't use `--reuse-values`: it keeps the old chart's defaults, and the upgrade fails when the new chart drops a setting.

   `--force-conflicts` lets Helm take back the Ingress rules. cert-manager edits the Ingresses when it gets or renews the certificate, and without this flag the upgrade can fail with `conflict with "cert-manager-challenges"`. The other `helm upgrade` commands in this guide use it for the same reason.

To go back to the previous version:

1. Stop Spacelift, so the new version does not run its database migrations again during the restore:

   ```shell
   kubectl scale deployment/<app name>-server deployment/<app name>-drain --replicas 0 --namespace <namespace>
   ```

2. Restore the database backup from step 2.
3. Roll back the Helm release. It starts the previous version with its usual number of replicas. `--force-conflicts` lets it take back the replica count that `kubectl scale` changed:

   ```shell
   helm rollback <app name> --namespace <namespace> --force-conflicts --wait --timeout 15m
   ```

## Scaling

The server and the drain run 3 replicas each. To change it, upgrade with new values, from the chart of the installed version (see steps 3 and 4 of [Upgrade](#upgrade)):

```shell
helm upgrade <app name> deployer/chart/spacelift-mp \
  --namespace <namespace> \
  --reset-then-reuse-values \
  --force-conflicts \
  --set spacelift.server.replicaCount=<n> \
  --set spacelift.drain.replicaCount=<n>
```

GKE Autopilot adds and removes nodes by itself. The database is scaled in Cloud SQL (the module input `database_tier`).

## Deletion

### Delete the app

Uninstall the Helm release, then delete the app. This works the same for every install, from the console or the command line, upgraded or not:

```shell
helm uninstall <app name> --namespace <namespace>
kubectl delete application <app name> --namespace <namespace>
```

`helm uninstall` keeps the Application on purpose, so delete it as the second step.

If you installed from the console, you can also delete the app on the **Kubernetes Engine > Applications** page of the console. A command-line install keeps running after that, so use `helm uninstall` for it. If the app was upgraded with Helm, run this command afterwards: the Helm release Secrets stay behind, and they hold the install values, the license included.

```shell
kubectl delete secret --namespace <namespace> --selector owner=helm,name=<app name>
```

### What stays in the namespace

- the Kubernetes service account from step 6, which you created;
- the TLS Secret `cert`, which cert-manager created;
- with an install from the command line: the Secrets `spacelift-credentials` and `spacelift-registry`, which you created.

If the namespace holds only Spacelift, `kubectl delete namespace <namespace>` removes them too.

### Cloud resources

The database, the buckets and the IP addresses stay, so you can install again on the same data. To delete them:

1. If you deleted the app just now, wait until `kubectl get ingress --namespace <namespace>` shows no Ingresses (about 5 minutes). GKE removes the load balancer in the background, and `tofu destroy` fails while it still uses the IP addresses.
2. The module protects the database from deletion. Turn it off: add `database_deletion_protection = false` to the `module "spacelift"` block in `main.tf`, and run `tofu apply`.
3. Run `tofu destroy` in the module's directory. This deletes all Spacelift data.

## Troubleshooting

- **The app is marked as failed.** Read the installer Job's log: `kubectl logs --namespace <namespace> job/<app name>-deployer`. It lists the containers that did not start and why.
  - `ImagePullBackOff` with `401 Unauthorized` from `oci.spacelift.io`: the registry username or password is wrong.
  - Errors from Cloud SQL or Cloud Storage: check the service account annotation (`iam.gke.io/gcp-service-account`) and the database grants.
- **`helm install` from the command line waits and times out, the pods show `CreateContainerConfigError`.** The Secret `spacelift-credentials` from [option 2](#option-2-install-from-the-command-line), step 2, is missing or has another name: `kubectl describe pod --namespace <namespace> <pod>` shows `secret "spacelift-credentials" not found`. Create it, and the pods start by themselves. If the pull secret `spacelift-registry` is missing, the pods show `ImagePullBackOff` instead, with `Unable to retrieve some image pull secrets` in their events.
- **404 or an invalid certificate right after the install.** Wait 10 minutes: the load balancer and the certificate take that long. Then check the certificate. With cert-manager: `kubectl describe certificate --namespace <namespace>`. With your own certificate: check that the Secret `cert` holds a certificate for the Spacelift domain.
- **A reinstall shows the old stacks and settings.** This is expected. Deleting the app doesn't touch Cloud SQL and the buckets, so a new install uses the same data. To start from scratch, delete the cloud resources too (see [Deletion](#deletion)).
