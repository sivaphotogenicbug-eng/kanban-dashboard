#!/usr/bin/env bash
# One-time bootstrap for the EC2 host: Docker + Jenkins (LTS) + swap.
# Tested target: Ubuntu Server 24.04 LTS.  Run:  sudo bash infra/ec2-setup.sh
set -euo pipefail

[[ $EUID -eq 0 ]] || { echo "run with sudo"; exit 1; }
export DEBIAN_FRONTEND=noninteractive

echo ">> base packages + Java 21 (required by Jenkins)"
apt-get update
apt-get install -y ca-certificates curl wget git fontconfig openjdk-21-jre

echo ">> Docker Engine (official repo)"
install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
chmod a+r /etc/apt/keyrings/docker.asc
echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo "$VERSION_CODENAME") stable" \
  > /etc/apt/sources.list.d/docker.list

echo ">> Jenkins LTS repo"
wget -qO /etc/apt/keyrings/jenkins-keyring.asc https://pkg.jenkins.io/debian-stable/jenkins.io-2026.key
echo "deb [signed-by=/etc/apt/keyrings/jenkins-keyring.asc] https://pkg.jenkins.io/debian-stable binary/" \
  > /etc/apt/sources.list.d/jenkins.list

apt-get update
apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin jenkins

echo ">> Docker log rotation"
mkdir -p /etc/docker
cat > /etc/docker/daemon.json <<'EOF'
{ "log-driver": "json-file", "log-opts": { "max-size": "10m", "max-file": "3" } }
EOF

echo ">> let jenkins (and ubuntu) use docker"
usermod -aG docker jenkins
id ubuntu >/dev/null 2>&1 && usermod -aG docker ubuntu

echo ">> state directory for blue-green deploys"
install -d -o jenkins -g jenkins /opt/kanban /opt/kanban/proxy

echo ">> 2 GB swap if the instance has < 3 GB RAM (npm build + Jenkins need headroom)"
if [[ $(free -m | awk '/^Mem:/{print $2}') -lt 3000 ]] && ! swapon --show | grep -q .; then
  fallocate -l 2G /swapfile && chmod 600 /swapfile && mkswap /swapfile && swapon /swapfile
  grep -q '^/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi

systemctl enable --now docker
systemctl restart docker
systemctl enable jenkins
systemctl restart jenkins     # restart so it picks up the docker group

echo
echo "Done. Docker: $(docker --version)"
echo "Jenkins: http://<EC2-public-IP>:8080"
echo "Initial admin password:  sudo cat /var/lib/jenkins/secrets/initialAdminPassword"
