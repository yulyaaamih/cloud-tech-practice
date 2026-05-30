#!/bin/bash

set -e

# Testing code
PREFIX=$1

# path to ssh public key
SSH_KEY=$2

REPO_URL="https://github.com/spring-projects/spring-petclinic.git"
ZONE="ru-central1-d"

if [ -z "$PREFIX" ]; then
  echo "Please provide prefix as the first argument"
  exit 1
fi

if [ ! -f "$SSH_KEY" ]; then
  echo "SSH key not found: $SSH_KEY"
  exit 1
fi

# for cleanup
IMAGE_NAME=""
REGISTRY_ID=""
SA_ID=""

cleanup() {
  echo "Running cleanup..."

  cd .. 2>/dev/null || true
  if [ -n "$PREFIX" ] && [ -d "$PREFIX" ]; then
    echo "Deleting folder ${PREFIX}..."
    rm -rf "$PREFIX"
  fi

  if [ -n "$IMAGE_NAME" ]; then
    echo "Deleting local docker image ${IMAGE_NAME}..."
    docker rmi -f "$IMAGE_NAME" 2>/dev/null || echo "local image not found"
  fi

  echo "Deleting builder cache..."
  docker builder prune -f 2>/dev/null || echo "failed to prune builder cache"

  echo "Deleting VM..."
  yc compute instance delete --name "${PREFIX}-docker-engine" 2>/dev/null || echo "VM not found"

  echo "Deleting subnet..."
  yc vpc subnet delete --name "${PREFIX}-subnet" 2>/dev/null || echo "subnet not found"

  echo "Deleting network..."
  yc vpc network delete --name "${PREFIX}-network" 2>/dev/null || echo "network not found"

  if [ -n "$SA_ID" ]; then
    echo "Deleting service account..."
    yc iam service-account delete --id "$SA_ID" 2>/dev/null || echo "no SA_ID provided"
  fi

  if [ -n "$REGISTRY_ID" ] && [ "$REGISTRY_ID" != "null" ]; then
    local img
    for img in $(yc container image list --registry-id "$REGISTRY_ID" --format json --jq '.[].id' 2>/dev/null); do
      echo "Deleting image ${img}..."
      yc container image delete "$img" 2>/dev/null || true
    done
    echo "Deleting registry ${REGISTRY_ID}..."
    yc container registry delete "$REGISTRY_ID" 2>/dev/null || echo "registry delete failed"
  fi

  echo "Cleanup done"
}
trap cleanup EXIT

# Clone project to new folder with name $PREFIX
echo "Cloning project..."
git clone "$REPO_URL" "$PREFIX"
cd "$PREFIX"

# Create container registry
echo "Creating container registry..."
REGISTRY_ID=$(yc container registry create --name "${PREFIX}-registry" --format json --jq '.id')

if [ -z "$REGISTRY_ID" ] || [ "$REGISTRY_ID" = "null" ]; then
  echo "Failed to create registry" >&2
  exit 1
fi
echo "Registry id is: $REGISTRY_ID"

# Auth
yc container registry configure-docker

# Configure IMAGE_NAME
IMAGE_NAME=cr.yandex/${REGISTRY_ID}/petclinic:latest
echo "image name: ${IMAGE_NAME}"

# Build docker
echo "Build docker image..."

docker build --provenance=false --sbom=false -t ${IMAGE_NAME} -f ../Dockerfile .

# Push docker image to yc registry
echo "Pushing docker image..."
docker push ${IMAGE_NAME}

# Create service account
echo "Create service account"
# Create account
SA_ID=$(yc iam service-account create --name "${PREFIX}-sa" --format json --jq '.id')
echo "Service account id: $SA_ID"

# Add role container-registry.images.puller to SA_ID account
FOLDER_ID=$(yc config get folder-id)
yc resource-manager folder add-access-binding \
  --id "$FOLDER_ID" \
  --role container-registry.images.puller \
  --subject "serviceAccount:${SA_ID}"

sleep 15

# Create network
echo "Create network: ${PREFIX}-network"
yc vpc network create --name "${PREFIX}-network"

# Create subnet with ip addresses 192.168.10.0/24
echo "Create subnet: ${PREFIX}-subnet"
yc vpc subnet create \
  --name "${PREFIX}-subnet" \
  --network-name "${PREFIX}-network" \
  --zone "$ZONE" \
  --range 192.168.10.0/24

# Create container solution VM
echo "Create VM: ${PREFIX}-docker-engine"

# Create specification file
cat > container-specification.yaml <<EOF
spec:
  containers:
    - image: ${IMAGE_NAME}
      securityContext:
        privileged: false
      stdin: false
      tty: false
      ports:
        - containerPort: 8080
          hostPort: 8080
  restartPolicy: Always
EOF

# Create VM
yc compute instance create-with-container \
  --name "${PREFIX}-docker-engine" \
  --zone "$ZONE" \
  --platform standard-v3 \
  --core-fraction 20 \
  --cores 2 \
  --memory 4 \
  --preemptible \
  --create-boot-disk "name=${PREFIX}-docker-engine-bootdisk,size=25,type=network-ssd" \
  --network-interface "subnet-name=${PREFIX}-subnet,nat-ip-version=ipv4" \
  --hostname "${PREFIX}-docker-engine" \
  --service-account-id "$SA_ID" \
  --coi-spec-file container-specification.yaml \
  --ssh-key "$SSH_KEY"

echo "All done"

EXTERNAL_IP=$(yc compute instance get --name "${PREFIX}-docker-engine" --format json --jq '.network_interfaces[0].primary_v4_address.one_to_one_nat.address')

if [ -n "$EXTERNAL_IP" ] && [ "$EXTERNAL_IP" != "null" ]; then
  echo "App: http://${EXTERNAL_IP}:8080"
else
  echo "no app running"
  exit 1
fi

echo "App running..."
echo "Enter to cleanup"
read
