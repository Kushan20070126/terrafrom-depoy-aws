terraform {
  required_version = ">= 1.5.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 5.0"
    }
  }
}

provider "aws" {
  region = var.aws_region
}

variable "aws_region" {
  type        = string
  description = "AWS region to deploy resources into."
  default     = "us-east-1"
}

variable "ami_id" {
  type        = string
  description = "Ubuntu AMI ID for the EC2 instance."
  default     = "ami-04b70fa74e45c3917"
}

variable "instance_type" {
  type        = string
  description = "EC2 instance type."
  default     = "t3.medium"
}

variable "key_name" {
  type        = string
  description = "Existing AWS key pair name for SSH."
  default     = "main-key"
}

variable "ssh_cidr" {
  type        = string
  description = "CIDR range allowed to SSH to EC2."
  default     = "0.0.0.0/0"
}

variable "dockerhub_username" {
  type        = string
  description = "Docker Hub username that owns your service images."
  default     = "kushanrandika"

  validation {
    condition     = length(trimspace(var.dockerhub_username)) > 0
    error_message = "Set dockerhub_username (for example via terraform.tfvars)."
  }
}

variable "image_tag" {
  type        = string
  description = "Docker image tag to deploy."
  default     = "latest"
}

# 1. Create VPC
resource "aws_vpc" "prod-vpc" {
  cidr_block = "10.0.0.0/16"
  tags       = { Name = "Dev" }
}

# 2. Internet Gateway
resource "aws_internet_gateway" "gw" {
  vpc_id = aws_vpc.prod-vpc.id
}

# 3. Route Table
resource "aws_route_table" "prod-route-table" {
  vpc_id = aws_vpc.prod-vpc.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.gw.id
  }
}

# 4. Subnet
resource "aws_subnet" "subnet-1" {
  vpc_id                  = aws_vpc.prod-vpc.id
  cidr_block              = "10.0.1.0/24"
  availability_zone       = "us-east-1a"
  map_public_ip_on_launch = true
}

resource "aws_route_table_association" "a" {
  subnet_id      = aws_subnet.subnet-1.id
  route_table_id = aws_route_table.prod-route-table.id
}

resource "aws_security_group" "allow_web" {
  name   = "allow_web_traffic"
  vpc_id = aws_vpc.prod-vpc.id

  ingress {
    description = "HTTPS"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  ingress {
    description = "HTTP"
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  ingress {
    description = "SSH"
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = [var.ssh_cidr]
  }

  ingress {
    description = "API Gateway"
    from_port   = 8765
    to_port     = 8765
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  ingress {
    description = "RabbitMQ UI"
    from_port   = 15672
    to_port     = 15672
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  ingress {
    description = "Eureka UI"
    from_port   = 8761
    to_port     = 8761
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

# 7. EC2 Instance
resource "aws_instance" "web-server-instance" {
  ami                         = var.ami_id
  instance_type               = var.instance_type
  subnet_id                   = aws_subnet.subnet-1.id
  key_name                    = var.key_name
  associate_public_ip_address = true
  vpc_security_group_ids      = [aws_security_group.allow_web.id]
  user_data_replace_on_change = true

  user_data = <<-EOF
              #!/bin/bash
              set -euxo pipefail

              export DEBIAN_FRONTEND=noninteractive
              apt-get update -y
              apt-get install -y docker.io docker-compose-v2 || apt-get install -y docker.io docker-compose

              systemctl start docker
              systemctl enable docker
              usermod -aG docker ubuntu || true

              mkdir -p /opt/ead2

              cat >/opt/ead2/docker-compose.yml <<'COMPOSE'
              services:
                mysql:
                  image: mysql:8.4
                  restart: unless-stopped
                  environment:
                    MYSQL_ROOT_PASSWORD: root
                    MYSQL_DATABASE: authdb
                  ports:
                    - "3306:3306"
                  volumes:
                    - mysql_data:/var/lib/mysql
                  healthcheck:
                    test: ["CMD-SHELL", "mysqladmin ping -h 127.0.0.1 -uroot -proot || exit 1"]
                    interval: 10s
                    timeout: 5s
                    retries: 10
                    start_period: 20s
                  networks:
                    - backend

                rabbitmq:
                  image: rabbitmq:3.13-management
                  restart: unless-stopped
                  environment:
                    RABBITMQ_DEFAULT_USER: guest
                    RABBITMQ_DEFAULT_PASS: guest
                  ports:
                    - "5672:5672"
                    - "15672:15672"
                  healthcheck:
                    test: ["CMD", "rabbitmq-diagnostics", "-q", "ping"]
                    interval: 10s
                    timeout: 5s
                    retries: 10
                    start_period: 20s
                  networks:
                    - backend

                eureka-server:
                  image: ${var.dockerhub_username}/eureka-server:${var.image_tag}
                  restart: unless-stopped
                  ports:
                    - "8761:8761"
                  networks:
                    - backend

                auth-service:
                  image: ${var.dockerhub_username}/auth-service:${var.image_tag}
                  restart: unless-stopped
                  environment:
                    SPRING_DATASOURCE_URL: jdbc:mysql://mysql:3306/authdb?createDatabaseIfNotExist=true&useSSL=false&serverTimezone=UTC
                    SPRING_DATASOURCE_USERNAME: root
                    SPRING_DATASOURCE_PASSWORD: root
                    EUREKA_CLIENT_SERVICEURL_DEFAULTZONE: http://eureka-server:8761/eureka
                  depends_on:
                    mysql:
                      condition: service_healthy
                    eureka-server:
                      condition: service_started
                  ports:
                    - "8081:8081"
                  networks:
                    - backend

                patient-service:
                  image: ${var.dockerhub_username}/patient-service:${var.image_tag}
                  restart: unless-stopped
                  environment:
                    SPRING_DATASOURCE_URL: jdbc:mysql://mysql:3306/patientdb?createDatabaseIfNotExist=true&useSSL=false&serverTimezone=UTC
                    SPRING_DATASOURCE_USERNAME: root
                    SPRING_DATASOURCE_PASSWORD: root
                    EUREKA_CLIENT_SERVICEURL_DEFAULTZONE: http://eureka-server:8761/eureka
                  depends_on:
                    mysql:
                      condition: service_healthy
                    eureka-server:
                      condition: service_started
                  ports:
                    - "8082:8082"
                  networks:
                    - backend

                doctor-service:
                  image: ${var.dockerhub_username}/doctor-service:${var.image_tag}
                  restart: unless-stopped
                  environment:
                    SPRING_DATASOURCE_URL: jdbc:mysql://mysql:3306/doctordb?createDatabaseIfNotExist=true&useSSL=false&serverTimezone=UTC
                    SPRING_DATASOURCE_USERNAME: root
                    SPRING_DATASOURCE_PASSWORD: root
                    EUREKA_CLIENT_SERVICEURL_DEFAULTZONE: http://eureka-server:8761/eureka
                  depends_on:
                    mysql:
                      condition: service_healthy
                    eureka-server:
                      condition: service_started
                  ports:
                    - "8083:8083"
                  networks:
                    - backend

                queue-service:
                  image: ${var.dockerhub_username}/queue-service:${var.image_tag}
                  restart: unless-stopped
                  environment:
                    SPRING_DATASOURCE_URL: jdbc:mysql://mysql:3306/queuedb?createDatabaseIfNotExist=true&useSSL=false&serverTimezone=UTC
                    SPRING_DATASOURCE_USERNAME: root
                    SPRING_DATASOURCE_PASSWORD: root
                    EUREKA_CLIENT_SERVICEURL_DEFAULTZONE: http://eureka-server:8761/eureka
                    SPRING_RABBITMQ_HOST: rabbitmq
                    SPRING_RABBITMQ_PORT: 5672
                    SPRING_RABBITMQ_USERNAME: guest
                    SPRING_RABBITMQ_PASSWORD: guest
                  depends_on:
                    mysql:
                      condition: service_healthy
                    rabbitmq:
                      condition: service_healthy
                    eureka-server:
                      condition: service_started
                  ports:
                    - "8085:8085"
                  networks:
                    - backend

                api-gateway:
                  image: ${var.dockerhub_username}/api-gateway:${var.image_tag}
                  restart: unless-stopped
                  environment:
                    EUREKA_CLIENT_SERVICEURL_DEFAULTZONE: http://eureka-server:8761/eureka
                  depends_on:
                    eureka-server:
                      condition: service_started
                    auth-service:
                      condition: service_started
                    patient-service:
                      condition: service_started
                    doctor-service:
                      condition: service_started
                    queue-service:
                      condition: service_started
                  ports:
                    - "8765:8765"
                  networks:
                    - backend

              volumes:
                mysql_data:

              networks:
                backend:
              COMPOSE

              cd /opt/ead2
              if docker compose version >/dev/null 2>&1; then
                docker compose pull
                docker compose up -d
              else
                docker-compose pull
                docker-compose up -d
              fi
              EOF

  tags = { Name = "web-server" }
}

output "ec2_public_ip" {
  value = aws_instance.web-server-instance.public_ip
}

output "api_gateway_url" {
  value = "http://${aws_instance.web-server-instance.public_ip}:8765"
}
