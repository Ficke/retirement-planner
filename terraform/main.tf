# Main Terraform configuration for RetirePlan GCP deployment

terraform {
  required_version = ">= 1.5"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 8.12"
    }
  }

  backend "gcs" {
    bucket = "retire-plan-tfstate-gen-lang-client-0372385774"
    prefix = "terraform/state/prod"
  }
}

provider "google" {
  project = var.project_id
  region  = var.region
}

# Enable required GCP APIs
resource "google_project_service" "required_apis" {
  for_each = toset([
    "run.googleapis.com",
    "cloudbuild.googleapis.com",
    "secretmanager.googleapis.com",
    "artifactregistry.googleapis.com",
    "iam.googleapis.com",
  ])

  service            = each.value
  disable_on_destroy = false
}

# Artifact Registry for Docker images
module "artifact_registry" {
  source = "./modules/artifact-registry"

  project_id    = var.project_id
  region        = var.region
  repository_id = var.artifact_registry_repository_id
}

# Secret Manager for sensitive configuration
module "secrets" {
  source = "./modules/secrets"

  project_id = var.project_id
  secrets    = var.secrets

  depends_on = [google_project_service.required_apis]
}

# Rust simulation service
module "rust_simulation" {
  source = "./modules/cloud-run"

  project_id   = var.project_id
  region       = var.region
  service_name = var.rust_service_name
  image        = var.rust_service_image

  # Pin Rayon to the CPU allocation instead of relying on host/cgroup
  # discovery, which can otherwise expose more host cores than the container.
  env_vars = {
    SIMULATION_THREADS         = var.rust_cpu_limit
    MAX_CONCURRENT_SIMULATIONS = "1"
  }
  secret_env_vars = {}

  # Resource limits optimized for compute-intensive simulations
  memory_limit = var.rust_memory_limit
  cpu_limit    = var.rust_cpu_limit

  # Scaling configuration
  min_instances = var.rust_min_instances
  max_instances = var.rust_max_instances

  # Timeout for long-running simulations
  timeout_seconds = var.rust_timeout_seconds

  # Network-reachable at its run.app URL, but invokable only by the web
  # service account through Cloud Run IAM.
  allow_unauthenticated = false
  ingress_settings      = "INGRESS_TRAFFIC_ALL"

  # Custom container port for Rust service
  container_port = 8081

  # One request per instance: simulations are CPU-bound and use Rayon to
  # parallelize across all available cores. Concurrent requests would contend
  # for the same threads.
  container_concurrency = 1

  # Liveness hits /healthz (added in main.rs). Startup probe stays TCP because
  # warp binds the listener before route registration completes; HTTP startup
  # would race with binary boot.
  liveness_probe_path = "/healthz"
  startup_probe_path  = null

  depends_on = [
    google_project_service.required_apis
  ]
}

# Cloud Run service for the Vite/Hono application
module "cloud_run" {
  source = "./modules/cloud-run"

  project_id   = var.project_id
  region       = var.region
  service_name = var.service_name
  image        = var.cloud_run_image

  # Environment variables (include Rust service URL)
  env_vars = merge(
    var.public_env_vars,
    {
      NODE_ENV         = var.environment
      RUST_SERVICE_URL = module.rust_simulation.service_url
    }
  )

  # Secret references from Secret Manager
  secret_env_vars = var.secret_env_vars

  # Resource limits
  memory_limit = var.memory_limit
  cpu_limit    = var.cpu_limit

  # Scaling configuration
  min_instances = var.min_instances
  max_instances = var.max_instances

  # Timeout
  timeout_seconds = var.timeout_seconds

  # Allow unauthenticated access (set to false for private apps)
  allow_unauthenticated = var.allow_unauthenticated

  depends_on = [
    google_project_service.required_apis,
    module.secrets,
    module.rust_simulation
  ]
}

# The Cloudflare Worker's identity for calling the private Rust service. It
# holds run.invoker on that service and nothing else.
#
# Its key is deliberately outside Terraform: google_service_account_key would
# write the private key into the GCS state bucket in plaintext, where Cloud
# Build can read it. The key is created with gcloud and installed as Worker
# secrets in one `wrangler secret bulk` call; see DEPLOYMENT.md.
resource "google_service_account" "edge_invoker" {
  account_id   = "edge-invoker"
  display_name = "Cloudflare Worker invoker for the simulation service"

  depends_on = [google_project_service.required_apis]
}

resource "google_cloud_run_v2_service_iam_member" "edge_invokes_rust" {
  name     = module.rust_simulation.service_name
  location = var.region
  role     = "roles/run.invoker"
  member   = "serviceAccount:${google_service_account.edge_invoker.email}"
}

resource "google_cloud_run_v2_service_iam_member" "web_invokes_rust" {
  name     = module.rust_simulation.service_name
  location = var.region
  role     = "roles/run.invoker"
  member   = "serviceAccount:${module.cloud_run.service_account_email}"
}

# Cloud Build reads the same immutable origin-secret version mounted by the
# candidate web revision so its pre-promotion smoke request can authenticate.
resource "google_secret_manager_secret_iam_member" "cloud_build_origin_secret_accessor" {
  count = var.enable_cloud_build_trigger ? 1 : 0

  project   = var.project_id
  secret_id = module.secrets.secret_ids["ORIGIN_SECRET"]
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${element(reverse(split("/", var.cloud_build_service_account)), 0)}"
}

# The deployment pipeline runs a read-only, no-lock plan to catch unapplied
# Terraform changes before promoting a new application revision.
resource "google_storage_bucket_iam_member" "cloud_build_tfstate_reader" {
  count = var.enable_cloud_build_trigger ? 1 : 0

  bucket = "retire-plan-tfstate-${var.project_id}"
  role   = "roles/storage.objectViewer"
  member = "serviceAccount:${element(reverse(split("/", var.cloud_build_service_account)), 0)}"
}

# Cloud Build trigger for production release tags (optional)
resource "google_cloudbuild_trigger" "release_tag" {
  count = var.enable_cloud_build_trigger ? 1 : 0

  name               = var.cloud_build_trigger_name
  description        = "Build and deploy production release tags"
  service_account    = var.cloud_build_service_account
  include_build_logs = "INCLUDE_BUILD_LOGS_WITH_STATUS"

  github {
    owner = var.github_owner
    name  = var.github_repo
    push {
      tag = "^deploy-.*$"
    }
  }

  filename = "cloudbuild.yaml"

  # Build-time substitutions passed as Kaniko --build-arg.
  # Use for VITE_* vars that must be baked into the client JS bundle.
  substitutions = var.build_substitutions

  depends_on = [google_project_service.required_apis]
}

moved {
  from = google_cloudbuild_trigger.main_branch
  to   = google_cloudbuild_trigger.release_tag
}
