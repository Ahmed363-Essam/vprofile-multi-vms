# Four EC2 instances, one ALB and one NAT Gateway. No variables/modules/loops.
# Region-specific Ubuntu 22.04 AMI verified on 2026-11-02.
terraform {
  required_version = ">= 1.7, < 2.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
}
provider "aws" {
  region = "us-east-1"
  default_tags {
    tags = { Project = "vprofile-lab", Environment = "lab", ManagedBy = "Terraform" }
  }
}



resource "aws_vpc" "main" {
  cidr_block       = "10.0.0.0/16"
  instance_tenancy = "default"

  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = {
    Name = "vprofile-lab-vpc"
  }
}



# create a intergate internet gateway
resource "aws_internet_gateway" "main" {
  vpc_id = aws_vpc.main.id
  tags = {
    Name = "vprofile-lab-igw"
  }
}


# create a public subnet
resource "aws_subnet" "public" {
  vpc_id                  = aws_vpc.main.id
  cidr_block              = "10.0.1.0/24"
  availability_zone       = "us-east-1a"
  map_public_ip_on_launch = true
  tags = {
    Name = "vprofile-lab-public-subnet"
  }
}

resource "aws_subnet" "private" {
  vpc_id            = aws_vpc.main.id
  cidr_block        = "10.0.2.0/24"
  availability_zone = "us-east-1a"
  tags              = { Name = "vprofile-private" }
}

# create a route table for the public subnet
resource "aws_route_table" "public" {
  vpc_id = aws_vpc.main.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.main.id
  }
}

# associate the public route table with the public subnet
resource "aws_route_table_association" "public" {
  subnet_id      = aws_subnet.public.id
  route_table_id = aws_route_table.public.id
}

# create an eip for the nat gateway
resource "aws_eip" "nat" {
  domain = "vpc"
  tags = {
    Name = "vprofile-lab-nat-eip"
  }
}
resource "aws_nat_gateway" "main" {
  subnet_id     = aws_subnet.public.id
  allocation_id = aws_eip.nat.id

  depends_on = [aws_internet_gateway.main]


  tags = {
    Name = "vprofile-lab-nat-gateway"
  }
}


resource "aws_route_table" "private" {
  vpc_id = aws_vpc.main.id
  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.main.id
  }
}

resource "aws_route_table_association" "private" {
  subnet_id      = aws_subnet.private.id
  route_table_id = aws_route_table.private.id
}

# create a security group for  nginx
resource "aws_security_group" "nginx_sg" {
  name        = "vprofile-lab-nginx-sg"
  description = "Allow HTTP and SSH traffic"
  vpc_id      = aws_vpc.main.id

  ingress {
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }
  # allow SSH from anywhere
  ingress {
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "vprofile-lab-nginx-sg"
  }
}
# # create a security group for  backend instances
resource "aws_security_group" "backend_sg" {
  name        = "vprofile-lab-backend-sg"
  description = "Allow HTTP traffic from ALB"
  vpc_id      = aws_vpc.main.id


  # allow SSH from anywhere
  ingress {
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }
  # allow mysql/aurora traffic from backend_sg
  ingress {
    from_port       = 3306
    to_port         = 3306
    protocol        = "tcp"
    security_groups = [aws_security_group.backend_sg.id]
  }
  # allow mamcached traffic from backend_sg
  ingress {
    from_port       = 11211
    to_port         = 11211
    protocol        = "tcp"
    security_groups = [aws_security_group.backend_sg.id]
  }
  # allow rabbit mq  traffic from backend_sg
  ingress {
    from_port       = 5672
    to_port         = 5672
    protocol        = "tcp"
    security_groups = [aws_security_group.backend_sg.id]
  }
  # allow nginx sg to connect with tomcat
  ingress {
    from_port       = 8080
    to_port         = 8080
    protocol        = "tcp"
    security_groups = [aws_security_group.nginx_sg.id]
  }


  # allow ICMP (IPv4) from anywhere
  ingress {
    from_port   = -1
    to_port     = -1
    protocol    = "icmp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "vprofile-lab-backend-sg"
  }

}


# createa key pair 
resource "tls_private_key" "vprofile_key" {
  algorithm = "RSA"
  rsa_bits  = 4096
}

# 2. Register the public key in AWS
resource "aws_key_pair" "vprofile_kp" {
  key_name   = "vprofile-lab-key"
  public_key = tls_private_key.vprofile_key.public_key_openssh
}

# 3. Save the private key (.pem) to your local machine
resource "local_file" "private_key_pem" {
  content         = tls_private_key.vprofile_key.private_key_pem
  filename        = "${path.module}/vprofile-lab-key.pem"
  file_permission = "0400" # Sets strict read-only permissions required by SSH
}

# create an ec2 
resource "aws_instance" "app01" {
  ami                         = "ami-0854c9e11e58609b3"
  instance_type               = "t3.micro"
  subnet_id                   = aws_subnet.public.id
  private_ip                  = "10.0.1.10"
  associate_public_ip_address = true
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
  depends_on = [aws_route_table_association.public]

  user_data_replace_on_change = true
}


# create ec2 db01
resource "aws_instance" "db01" {
  ami                         = "ami-0854c9e11e58609b3"
  instance_type               = "t3.micro"
  subnet_id                   = aws_subnet.public.id
  private_ip                  = "10.0.2.40"
  associate_public_ip_address = true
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
  depends_on = [aws_route_table_association.public]

  user_data_replace_on_change = true
}


# create ec2 db01
resource "aws_instance" "db01" {
  ami                         = "ami-0854c9e11e58609b3"
  instance_type               = "t3.micro"
  subnet_id                   = aws_subnet.public.id
  private_ip                  = "10.0.2.40"
  associate_public_ip_address = true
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
  depends_on = [aws_route_table_association.public]

  user_data_replace_on_change = true
}