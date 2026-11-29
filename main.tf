# vprofile multi-tier lab on EC2 (no variables/modules/loops).
#
# Traffic flow:  Internet -> nginx (public subnet, :80) -> app01 Tomcat (:8080)
#                app01 -> db01 (MySQL :3306), mc01 (Memcached :11211), rmq01 (RabbitMQ :5672)
#
# - nginx is the only instance with a public IP. It is also the SSH bastion.
# - app01, db01, mc01, rmq01 live in the private subnet and reach the internet via the NAT GW.
# - A Route 53 private hosted zone + DHCP search domain lets the app resolve the short
#   hostnames used in application.properties (db01, mc01, rmq01) with no code change.
terraform {
  required_version = ">= 1.7, < 2.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
    tls = {
      source  = "hashicorp/tls"
      version = "~> 4.0"
    }
    local = {
      source  = "hashicorp/local"
      version = "~> 2.5"
    }
  }
}

provider "aws" {
  region = "eu-north-1" # only region allowed by the AWS Organization SCP
  default_tags {
    tags = { Project = "vprofile-lab", Environment = "lab", ManagedBy = "Terraform" }
  }
}

# ---------------------------------------------------------------------------
# Network
# ---------------------------------------------------------------------------
resource "aws_vpc" "main" {
  cidr_block       = "10.0.0.0/16"
  instance_tenancy = "default"

  # Both are required for Route 53 private hosted zones to resolve
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = { Name = "vprofile-lab-vpc" }
}

# DHCP options: adds "vprofile.internal" as the DNS search domain on every instance,
# so "db01" resolves to "db01.vprofile.internal" from the private hosted zone.
resource "aws_vpc_dhcp_options" "main" {
  domain_name         = "vprofile.internal"
  domain_name_servers = ["AmazonProvidedDNS"]
  tags                = { Name = "vprofile-lab-dhcp" }
}

resource "aws_vpc_dhcp_options_association" "main" {
  vpc_id          = aws_vpc.main.id
  dhcp_options_id = aws_vpc_dhcp_options.main.id
}

resource "aws_internet_gateway" "main" {
  vpc_id = aws_vpc.main.id
  tags   = { Name = "vprofile-lab-igw" }
}

resource "aws_subnet" "public" {
  vpc_id                  = aws_vpc.main.id
  cidr_block              = "10.0.1.0/24"
  availability_zone       = "eu-north-1a"
  map_public_ip_on_launch = true
  tags                    = { Name = "vprofile-lab-public-subnet" }
}

resource "aws_subnet" "private" {
  vpc_id            = aws_vpc.main.id
  cidr_block        = "10.0.2.0/24"
  availability_zone = "eu-north-1a"
  tags              = { Name = "vprofile-lab-private-subnet" }
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.main.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.main.id
  }
  tags = { Name = "vprofile-lab-public-rt" }
}

resource "aws_route_table_association" "public" {
  subnet_id      = aws_subnet.public.id
  route_table_id = aws_route_table.public.id
}

resource "aws_eip" "nat" {
  domain = "vpc"
  tags   = { Name = "vprofile-lab-nat-eip" }
}

resource "aws_nat_gateway" "main" {
  subnet_id     = aws_subnet.public.id
  allocation_id = aws_eip.nat.id
  depends_on    = [aws_internet_gateway.main]
  tags          = { Name = "vprofile-lab-nat-gateway" }
}

resource "aws_route_table" "private" {
  vpc_id = aws_vpc.main.id
  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.main.id
  }
  tags = { Name = "vprofile-lab-private-rt" }
}

resource "aws_route_table_association" "private" {
  subnet_id      = aws_subnet.private.id
  route_table_id = aws_route_table.private.id
}

# ---------------------------------------------------------------------------
# Security groups
# ---------------------------------------------------------------------------
# nginx: public entry point + SSH bastion
resource "aws_security_group" "nginx_sg" {
  name        = "vprofile-lab-nginx-sg"
  description = "HTTP from internet, SSH for admin"
  vpc_id      = aws_vpc.main.id

  ingress {
    description = "HTTP from anywhere"
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  # TIP: replace 0.0.0.0/0 with "<your-public-ip>/32" to lock SSH down
  ingress {
    description = "SSH"
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  # Terraform removes AWS's default egress rule, so it must be declared explicitly
  egress {
    description = "All outbound"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = { Name = "vprofile-lab-nginx-sg" }
}

# backend: app01, db01, mc01, rmq01 (private subnet)
resource "aws_security_group" "backend_sg" {
  name        = "vprofile-lab-backend-sg"
  description = "Backend tier: Tomcat, MySQL, Memcached, RabbitMQ"
  vpc_id      = aws_vpc.main.id

  ingress {
    description     = "Tomcat from nginx"
    from_port       = 8080
    to_port         = 8080
    protocol        = "tcp"
    security_groups = [aws_security_group.nginx_sg.id]
  }

  # "self = true" = traffic from other members of this SG (avoids a self-reference cycle)
  ingress {
    description = "MySQL between backend instances"
    from_port   = 3306
    to_port     = 3306
    protocol    = "tcp"
    self        = true
  }

  ingress {
    description = "Memcached between backend instances"
    from_port   = 11211
    to_port     = 11211
    protocol    = "tcp"
    self        = true
  }

  ingress {
    description = "RabbitMQ between backend instances"
    from_port   = 5672
    to_port     = 5672
    protocol    = "tcp"
    self        = true
  }

  ingress {
    description     = "SSH only via the nginx bastion"
    from_port       = 22
    to_port         = 22
    protocol        = "tcp"
    security_groups = [aws_security_group.nginx_sg.id]
  }

  ingress {
    description = "ICMP (ping) from inside the VPC"
    from_port   = -1
    to_port     = -1
    protocol    = "icmp"
    cidr_blocks = [aws_vpc.main.cidr_block]
  }

  egress {
    description = "All outbound (via NAT)"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = { Name = "vprofile-lab-backend-sg" }
}

# ---------------------------------------------------------------------------
# SSH key pair
# ---------------------------------------------------------------------------
resource "tls_private_key" "vprofile_key" {
  algorithm = "RSA"
  rsa_bits  = 4096
}

resource "aws_key_pair" "vprofile_kp" {
  key_name   = "vprofile-lab-key"
  public_key = tls_private_key.vprofile_key.public_key_openssh
}

# Private key saved locally (git-ignored). NOTE: it is also stored in terraform.tfstate.
resource "local_file" "private_key_pem" {
  content         = tls_private_key.vprofile_key.private_key_pem
  filename        = "${path.module}/vprofile-lab-key.pem"
  file_permission = "0400"
}

# ---------------------------------------------------------------------------
# EC2 instances
# ---------------------------------------------------------------------------
# nginx01 - Ubuntu, public subnet, reverse proxy to app01:8080
resource "aws_instance" "nginx01" {
  ami                         = "ami-05253e540604dbbae" # Ubuntu 26.04 (Canonical)
  instance_type               = "t3.micro"
  subnet_id                   = aws_subnet.public.id
  private_ip                  = "10.0.1.10"
  associate_public_ip_address = true
  key_name                    = aws_key_pair.vprofile_kp.key_name
  vpc_security_group_ids      = [aws_security_group.nginx_sg.id]
  credit_specification {
    cpu_credits = "standard"
  }
  metadata_options {
    http_tokens = "required"
  }
  root_block_device {
    volume_size           = 10
    volume_type           = "gp3"
    encrypted             = true
    delete_on_termination = true
  }
  tags       = { Name = "nginx01" }
  depends_on = [aws_route_table_association.public]
}

# app01 - Tomcat
resource "aws_instance" "app01" {
  ami                         = "ami-0854c9e11e58609b3" # RHEL 10.2 (Red Hat)
  instance_type               = "t3.micro"
  subnet_id                   = aws_subnet.private.id
  private_ip                  = "10.0.2.10"
  associate_public_ip_address = false
  key_name                    = aws_key_pair.vprofile_kp.key_name
  vpc_security_group_ids      = [aws_security_group.backend_sg.id]
  credit_specification {
    cpu_credits = "standard"
  }
  metadata_options {
    http_tokens = "required"
  }
  root_block_device {
    volume_size           = 12
    volume_type           = "gp3"
    encrypted             = true
    delete_on_termination = true
  }
  tags       = { Name = "app01" }
  depends_on = [aws_route_table_association.private, aws_nat_gateway.main]
}

# db01 - MySQL
resource "aws_instance" "db01" {
  ami                         = "ami-0854c9e11e58609b3" # RHEL 10.2 (Red Hat)
  instance_type               = "t3.micro"
  subnet_id                   = aws_subnet.private.id
  private_ip                  = "10.0.2.20"
  associate_public_ip_address = false
  key_name                    = aws_key_pair.vprofile_kp.key_name
  vpc_security_group_ids      = [aws_security_group.backend_sg.id]
  credit_specification {
    cpu_credits = "standard"
  }
  metadata_options {
    http_tokens = "required"
  }
  root_block_device {
    volume_size           = 12
    volume_type           = "gp3"
    encrypted             = true
    delete_on_termination = true
  }
  tags       = { Name = "db01" }
  depends_on = [aws_route_table_association.private, aws_nat_gateway.main]
}

# mc01 - Memcached
resource "aws_instance" "mc01" {
  ami                         = "ami-0854c9e11e58609b3" # RHEL 10.2 (Red Hat)
  instance_type               = "t3.micro"
  subnet_id                   = aws_subnet.private.id
  private_ip                  = "10.0.2.30"
  associate_public_ip_address = false
  key_name                    = aws_key_pair.vprofile_kp.key_name
  vpc_security_group_ids      = [aws_security_group.backend_sg.id]
  credit_specification {
    cpu_credits = "standard"
  }
  metadata_options {
    http_tokens = "required"
  }
  root_block_device {
    volume_size           = 10
    volume_type           = "gp3"
    encrypted             = true
    delete_on_termination = true
  }
  tags       = { Name = "mc01" }
  depends_on = [aws_route_table_association.private, aws_nat_gateway.main]
}

# rmq01 - RabbitMQ
resource "aws_instance" "rmq01" {
  ami                         = "ami-0854c9e11e58609b3" # RHEL 10.2 (Red Hat)
  instance_type               = "t3.micro"
  subnet_id                   = aws_subnet.private.id
  private_ip                  = "10.0.2.40"
  associate_public_ip_address = false
  key_name                    = aws_key_pair.vprofile_kp.key_name
  vpc_security_group_ids      = [aws_security_group.backend_sg.id]
  credit_specification {
    cpu_credits = "standard"
  }
  metadata_options {
    http_tokens = "required"
  }
  root_block_device {
    volume_size           = 10
    volume_type           = "gp3"
    encrypted             = true
    delete_on_termination = true
  }
  tags       = { Name = "rmq01" }
  depends_on = [aws_route_table_association.private, aws_nat_gateway.main]
}

# ---------------------------------------------------------------------------
# Route 53 private hosted zone (internal DNS)
# ---------------------------------------------------------------------------
resource "aws_route53_zone" "private" {
  name = "vprofile.internal"
  vpc {
    vpc_id = aws_vpc.main.id
  }
  tags = { Name = "vprofile-lab-private-zone" }
}

resource "aws_route53_record" "nginx01" {
  zone_id = aws_route53_zone.private.zone_id
  name    = "nginx01.vprofile.internal"
  type    = "A"
  ttl     = 300
  records = [aws_instance.nginx01.private_ip]
}

resource "aws_route53_record" "app01" {
  zone_id = aws_route53_zone.private.zone_id
  name    = "app01.vprofile.internal"
  type    = "A"
  ttl     = 300
  records = [aws_instance.app01.private_ip]
}

resource "aws_route53_record" "db01" {
  zone_id = aws_route53_zone.private.zone_id
  name    = "db01.vprofile.internal"
  type    = "A"
  ttl     = 300
  records = [aws_instance.db01.private_ip]
}

resource "aws_route53_record" "mc01" {
  zone_id = aws_route53_zone.private.zone_id
  name    = "mc01.vprofile.internal"
  type    = "A"
  ttl     = 300
  records = [aws_instance.mc01.private_ip]
}

resource "aws_route53_record" "rmq01" {
  zone_id = aws_route53_zone.private.zone_id
  name    = "rmq01.vprofile.internal"
  type    = "A"
  ttl     = 300
  records = [aws_instance.rmq01.private_ip]
}

# ---------------------------------------------------------------------------
# Outputs
# ---------------------------------------------------------------------------
output "app_url" {
  value = "http://${aws_instance.nginx01.public_ip}"
}

output "nginx_public_ip" {
  value = aws_instance.nginx01.public_ip
}

output "private_ips" {
  value = {
    nginx01 = aws_instance.nginx01.private_ip
    app01   = aws_instance.app01.private_ip
    db01    = aws_instance.db01.private_ip
    mc01    = aws_instance.mc01.private_ip
    rmq01   = aws_instance.rmq01.private_ip
  }
}

output "ssh_nginx" {
  value = "ssh -i vprofile-lab-key.pem ubuntu@${aws_instance.nginx01.public_ip}"
}

# Jump through nginx (Ubuntu user "ubuntu") to a private RHEL instance (user "ec2-user").
# Swap the last IP for db01/mc01/rmq01 as needed.
output "ssh_backend_example" {
  value = "ssh -i vprofile-lab-key.pem -o ProxyCommand=\"ssh -i vprofile-lab-key.pem -W %h:%p ubuntu@${aws_instance.nginx01.public_ip}\" ec2-user@${aws_instance.app01.private_ip}"
}
