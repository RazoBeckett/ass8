terraform {
  required_version = ">= 1.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

# Configure AWS Provider
provider "aws" {
  region = var.aws_region
}

# ============================================
# VARIABLES
# ============================================

variable "aws_region" {
  description = "AWS region for resources"
  type        = string
  default     = "us-east-1"
}

variable "instance_type" {
  description = "EC2 instance type (t3.micro with --force flag for minikube)"
  type        = string
  default     = "t3.micro"
}

variable "ami_id" {
  description = "Ubuntu 22.04 LTS AMI ID (update for your region)"
  type        = string
  default     = "ami-0c55b159cbfafe1f0" # Ubuntu 22.04 LTS us-east-1
}

variable "ssh_key_name" {
  description = "Name of existing SSH key pair in AWS"
  type        = string
  default     = "contact+aws"
}

variable "ssh_private_key_path" {
  description = "Path to SSH private key for connection"
  type        = string
  default     = "~/.ssh/contact+aws"
}

variable "instance_name" {
  description = "Name tag for the EC2 instance"
  type        = string
  default     = "minikube-ec2"
}

# ============================================
# SECURITY GROUP
# ============================================

resource "aws_security_group" "minikube_sg" {
  name        = "minikube-security-group"
  description = "Security group for minikube EC2 instance"
  vpc_id      = data.aws_vpc.default.id

  # SSH access
  ingress {
    description = "SSH from anywhere"
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  # HTTP (for minikube dashboard)
  ingress {
    description = "HTTP from anywhere"
    from_port   = 30000
    to_port     = 32767
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  # Kubernetes API server
  ingress {
    description = "Kubernetes API from anywhere"
    from_port   = 8443
    to_port     = 8443
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  # Allow all outbound
  egress {
    description = "Allow all outbound"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "minikube-sg"
  }
}

# Get default VPC
data "aws_vpc" "default" {
  default = true
}

data "aws_subnets" "default" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.default.id]
  }
}

# ============================================
# EC2 INSTANCE
# ============================================

resource "aws_instance" "minikube_ec2" {
  ami           = var.ami_id
  instance_type = var.instance_type
  key_name      = var.ssh_key_name

  # Network interface configuration
  subnet_id = data.aws_subnets.default.ids[0]

  # Security groups
  vpc_security_group_ids = [aws_security_group.minikube_sg.id]

  # Tags
  tags = {
    Name = var.instance_name
  }

  # ---------------------------------------------------------
  # REMOTE-EXEC PROVIDER: Install Docker and Minikube
  # ---------------------------------------------------------

  connection {
    type        = "ssh"
    user        = "ubuntu"
    host        = self.public_ip
    private_key = file(var.ssh_private_key_path)
    timeout     = "5m"
    agent       = false
  }

  # Wait for cloud-init to complete before running commands
  provisioner "remote-exec" {
    inline = [
      "echo 'Waiting for cloud-init to complete...'",
      "cloud-init status --wait || true",
      "echo 'Cloud-init completed, starting installation...'"
    ]
  }

  # Install dependencies: Docker, curl, conntrack
  provisioner "remote-exec" {
    inline = [
      "echo 'Updating package list...'",
      "sudo apt-get update -y",
      "",
      "echo 'Installing Docker and dependencies...'",
      "sudo apt-get install -y docker.io curl ca-certificates conntrack",
      "",
      "echo 'Ensuring Docker service is enabled...'",
      "sudo systemctl enable docker",
      "sudo systemctl start docker",
      "",
      "echo 'Adding ubuntu user to docker group...'",
      "sudo usermod -aG docker ubuntu"
    ]
  }

  # Download and install Minikube
  provisioner "remote-exec" {
    inline = [
      "echo 'Downloading Minikube...'",
      "curl -LO https://storage.googleapis.com/minikube/releases/latest/minikube-linux-amd64",
      "",
      "echo 'Installing Minikube...'",
      "sudo install minikube-linux-amd64 /usr/local/bin/minikube",
      "sudo chmod +x /usr/local/bin/minikube",
      "",
      "echo 'Cleaning up installer...'",
      "rm -f minikube-linux-amd64",
      "",
      "echo 'Verifying Minikube installation...'",
      "minikube version"
    ]
  }

  # Install kubectl (optional but recommended)
  provisioner "remote-exec" {
    inline = [
      "echo 'Installing kubectl...'",
      "curl -LO \"https://storage.googleapis.com/kubernetes-release/release/$(curl -L https://storage.googleapis.com/kubernetes-release/release/stable.txt)/bin/linux/amd64/kubectl\"",
      "sudo install kubectl /usr/local/bin/kubectl",
      "sudo chmod +x /usr/local/bin/kubectl",
      "rm -f kubectl",
      "",
      "echo 'Verifying kubectl installation...'",
      "kubectl version --client"
    ]
  }

  # Start Minikube with Docker driver
  provisioner "remote-exec" {
    inline = [
      "echo 'Starting Minikube with Docker driver...'",
      "minikube start --driver=docker --force",
      "",
      "echo 'Minikube status:'",
      "minikube status",
      "",
      "echo 'Getting cluster info...'",
      "kubectl cluster-info",
      "",
      "echo 'Listing nodes...'",
      "kubectl get nodes"
    ]
  }

  # ---------------------------------------------------------
  # FILE PROVISIONER: Copy YAML files to instance
  # ---------------------------------------------------------

  provisioner "file" {
    source      = "app.yaml"
    destination = "/home/ubuntu/app.yaml"
  }

  provisioner "file" {
    source      = "postgres.yaml"
    destination = "/home/ubuntu/postgres.yaml"
  }

  provisioner "file" {
    source      = "service.yaml"
    destination = "/home/ubuntu/service.yaml"
  }

  # ---------------------------------------------------------
  # APPLY KUBERNETES MANIFESTS
  # ---------------------------------------------------------

  provisioner "remote-exec" {
    inline = [
      "echo 'Applying Kubernetes manifests...'",
      "kubectl apply -f /home/ubuntu/postgres.yaml",
      "kubectl apply -f /home/ubuntu/app.yaml",
      "kubectl apply -f /home/ubuntu/service.yaml",
      "",
      "echo 'Checking deployed resources...'",
      "kubectl get all"
    ]
  }
}

# ============================================
# OUTPUTS
# ============================================

output "ec2_instance_ip" {
  description = "Public IP address of the EC2 instance"
  value       = aws_instance.minikube_ec2.public_ip
}

output "ec2_instance_id" {
  description = "EC2 instance ID"
  value       = aws_instance.minikube_ec2.id
}

output "ssh_connection" {
  description = "SSH command to connect to the instance"
  value       = "ssh -i ${var.ssh_private_key_path} ubuntu@${aws_instance.minikube_ec2.public_ip}"
}

output "minikube_status" {
  description = "Commands to check minikube status"
  value       = "ssh -i ${var.ssh_private_key_path} ubuntu@${aws_instance.minikube_ec2.public_ip} 'minikube status'"
}