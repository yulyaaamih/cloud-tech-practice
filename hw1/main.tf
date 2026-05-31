terraform {
  required_providers {
    yandex = {
      source = "yandex-cloud/yandex"
    }
  }
}

# Testing code
variable "prefix" {
  type        = string
  description = "Testing code"
}

# cloud_id
variable "cloud_id" {
  type        = string
  description = "cloud_id"
}

# folder_id
variable "folder_id" {
  type        = string
  description = "folder_id"
}

# Compute zone
variable "compute_zone" {
  type        = string
  description = "Compute zone"
  default     = "ru-central1-d"
}

# ssh key path
variable "ssh_key" {
  type        = string
  description = "ssh key path"
  default     = "/root/.ssh/id_ed25519.pub"
}

# repo url
variable "repo_url" {
  type        = string
  description = "repo url"
  default     = "https://github.com/spring-projects/spring-petclinic.git"
}

output "initial_pramas" {
  value = {
    prefix = "Prefix is ${var.prefix}"
    cloud_id = "Cloud id is ${var.cloud_id}"
    folder_id = "Folder id is ${var.folder_id}"
    compute_zone = "Compute zone is ${var.compute_zone}"
  }
}

# Auth
provider "yandex" {
  cloud_id     = var.cloud_id
  folder_id    = var.folder_id
}

# Create container registry
resource "yandex_container_registry" "registry" {
  name      = "${var.prefix}-registry"
  folder_id = var.folder_id
}

# Create service account
resource "yandex_iam_service_account" "sa" {
  name      = "${var.prefix}-sa"
  folder_id = var.folder_id
}

# Add role container-registry.images.puller to SA account
resource "yandex_resourcemanager_folder_iam_member" "sa_puller" {
  folder_id = var.folder_id
  role      = "container-registry.images.puller"
  member    = "serviceAccount:${yandex_iam_service_account.sa.id}"
}


# Configure IMAGE_NAME
locals {
  image_name = "cr.yandex/${yandex_container_registry.registry.id}/petclinic:latest"
}

# Docker build and push
resource "null_resource" "build_and_push" {

  lifecycle {
    precondition {
      condition     = fileexists("${path.module}/Dockerfile")
      error_message = "Dockerfile not found"
    }
  }

  depends_on = [
    yandex_container_registry.registry,
    yandex_resourcemanager_folder_iam_member.sa_puller,
  ]

  triggers = {
    image_name = local.image_name
    prefix     = var.prefix
  }

  # Build and push (on create)
  provisioner "local-exec" {
    interpreter = ["/bin/bash", "-c"]
    command     = <<-EOT
      set -e

      rm -rf "${var.prefix}"
      git clone "${var.repo_url}" "${var.prefix}"
      cd "${var.prefix}"

      yc container registry configure-docker

      echo "Deleting builder cache..."
      docker builder prune -f 2>/dev/null || echo "failed to prune builder cache"
      docker build --provenance=false --sbom=false \
          -t "${local.image_name}" -f "../Dockerfile" .

      docker push "${local.image_name}"

    EOT
  }

  provisioner "local-exec" {
    when       = destroy
    on_failure = continue
    command    = <<-EOT
      for img in $(yc container image list --registry-id ${self.triggers.registry_id} --format json --jq '.[].id' 2>/dev/null); do
        yc container image delete "$img" 2>/dev/null || true
      done
    EOT
  }

  # Cleanup local image on destroy
  provisioner "local-exec" {
    when       = destroy
    on_failure = continue
    command    = "docker rmi -f ${self.triggers.image_name} 2>/dev/null || true"
  }

  # Cleanup local folder on destroy
  provisioner "local-exec" {
    when       = destroy
    on_failure = continue
    command    = "rm -rf ${self.triggers.prefix}"
  }
}

# Create network
resource "yandex_vpc_network" "network" {
  name = "${var.prefix}-network"
}

# Create subnet 192.168.10.0/24
resource "yandex_vpc_subnet" "subnet" {
  name           = "${var.prefix}-subnet"
  zone           = var.compute_zone
  network_id     = yandex_vpc_network.network.id
  v4_cidr_blocks = ["192.168.10.0/24"]
}

# Create specification file
locals {
  container_specification = <<-EOT
    spec:
      containers:
        - image: ${local.image_name}
          securityContext:
            privileged: false
          stdin: false
          tty: false
          ports:
            - containerPort: 8080
              hostPort: 8080
      restartPolicy: Always
  EOT
}

# Create container solution VM
data "yandex_compute_image" "coi" {
  family = "container-optimized-image"
}

# Create VM
resource "yandex_compute_instance" "vm" {
  depends_on = [null_resource.build_and_push]

  name        = "${var.prefix}-docker-engine"
  hostname    = "${var.prefix}-docker-engine"
  platform_id = "standard-v3"
  zone        = var.compute_zone

  service_account_id = yandex_iam_service_account.sa.id

  resources {
    cores         = 2
    memory        = 4
    core_fraction = 20
  }

  scheduling_policy {
    preemptible = true
  }

  boot_disk {
    initialize_params {
      image_id = data.yandex_compute_image.coi.id
      size     = 25
      type     = "network-ssd"
    }
  }

  network_interface {
    subnet_id = yandex_vpc_subnet.subnet.id
    nat       = true
  }

  metadata = {
    docker-container-declaration = local.container_specification
    ssh-keys = "${var.prefix}-user:${file(var.ssh_key)}"
  }
}

output "app_url" {
  value = "http://${yandex_compute_instance.vm.network_interface.0.nat_ip_address}:8080"
}
