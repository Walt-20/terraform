terraform {
  required_version = ">=1.5.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

provider "aws" {
  region = "us-east-1"
}

resource "aws_vpc" "my_vpc" {
  cidr_block           = "10.0.0.0/16"
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = {
    Name = "MyVPC"
  }
}

resource "aws_subnet" "public_subnet_az1" {
  vpc_id                  = aws_vpc.my_vpc.id
  cidr_block              = "10.0.0.0/24"
  availability_zone       = "us-east-1a"
  map_public_ip_on_launch = true

  tags = {
    Name = "Public-Sbunet-AZ1"
  }
}

resource "aws_subnet" "public_subnet_az2" {
  vpc_id                  = aws_vpc.my_vpc.id
  cidr_block              = "10.0.1.0/24"
  availability_zone       = "us-east-1b"
  map_public_ip_on_launch = true

  tags = {
    Name = "Public-Sbunet-AZ2"
  }
}

resource "aws_subnet" "private_subnet_az1" {
  vpc_id            = aws_vpc.my_vpc.id
  cidr_block        = "10.0.2.0/24"
  availability_zone = "us-east-1a"

  tags = {
    Name = "Public-Sbunet-AZ1"
  }
}

resource "aws_subnet" "private_subnet_az2" {
  vpc_id            = aws_vpc.my_vpc.id
  cidr_block        = "10.0.3.0/24"
  availability_zone = "us-east-1b"

  tags = {
    Name = "Public-Sbunet-AZ2"
  }
}

// internet gateway
resource "aws_internet_gateway" "MyIGW" {
  vpc_id = aws_vpc.my_vpc.id

  tags = {
    Name = "MyIGW"
  }
}

// create and configure route tables
resource "aws_route_table" "Public-RT" {
  vpc_id = aws_vpc.my_vpc.id
}

// route table public access
resource "aws_route" "public_internet_access" {
  route_table_id         = aws_route_table.Public-RT.id
  destination_cidr_block = "0.0.0.0/0"
  gateway_id             = aws_internet_gateway.MyIGW.id
}

// associating the RT with public subnet az1 and az2
resource "aws_route_table_association" "public_route_table_az1" {
  subnet_id      = aws_subnet.public_subnet_az1.id
  route_table_id = aws_route_table.Public-RT.id
}

resource "aws_route_table_association" "public_route_table_az2" {
  subnet_id      = aws_subnet.public_subnet_az2.id
  route_table_id = aws_route_table.Public-RT.id
}

// create route table for private subnet
resource "aws_route_table" "Private-RT" {
  vpc_id = aws_vpc.my_vpc.id
}

// route table private access
resource "aws_route_table_association" "private_route_table_az1" {
  subnet_id      = aws_subnet.private_subnet_az1.id
  route_table_id = aws_route_table.Private-RT.id
}

resource "aws_route_table_association" "private_route_table_az2" {
  subnet_id      = aws_subnet.private_subnet_az2.id
  route_table_id = aws_route_table.Private-RT.id
}

// NAT Gateway
// Elastic IP
resource "aws_eip" "nat_eip" {
  domain = "vpc"

  tags = {
    Name = "NAT-Gateway-EIP"
  }
}

// Create the NAT Gateway
resource "aws_nat_gateway" "MyNATGateway" {
  subnet_id     = aws_subnet.public_subnet_az1.id
  allocation_id = aws_eip.nat_eip.id

  tags = {
    Name = "My-NAT-Gateway"
  }

  depends_on = [aws_internet_gateway.MyIGW]
}

// 
resource "aws_route" "private_nat_access" {
  route_table_id         = aws_route_table.Private-RT.id
  destination_cidr_block = "0.0.0.0/0"
  nat_gateway_id         = aws_nat_gateway.MyNATGateway.id
}

// Create a security group
// This will control inbound and outbound traffic
resource "aws_security_group" "WebServerSG" {
  name        = "WebServerSG"
  description = "Security Group for web servers"
  vpc_id      = aws_vpc.my_vpc.id

  tags = {
    Name = "WebServerSG"
  }
}

// let's allow http and https traffic
resource "aws_vpc_security_group_ingress_rule" "http_80" {
  security_group_id = aws_security_group.WebServerSG.id
  ip_protocol       = "tcp"
  from_port         = 80
  to_port           = 80
  cidr_ipv4         = "0.0.0.0/0"
  description       = "Allow HTTP traffic from anywhere"
}

resource "aws_vpc_security_group_ingress_rule" "https_443" {
  security_group_id = aws_security_group.WebServerSG.id
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  cidr_ipv4         = "0.0.0.0/0"
  description       = "Allow HTTPS traffic from anywhere"
}

// Create a security group for the database
resource "aws_security_group" "DBServerSG" {
  name        = "DBServerSG"
  description = "Security Group for Database servers"
  vpc_id      = aws_vpc.my_vpc.id

  tags = {
    Name = "DBServerSG"
  }
}

// allows MySQL/Aurora traffic from web servers only.
resource "aws_vpc_security_group_ingress_rule" "mysql_from_app_sg" {
  security_group_id            = aws_security_group.DBServerSG.id
  ip_protocol                  = "tcp"
  from_port                    = 3306
  to_port                      = 3306
  referenced_security_group_id = aws_security_group.WebServerSG.id
  description                  = "Allow MySQL from source security group"
}

variable "my_ip" {
  description = "Your public IP, allowed to SSH to the web server (set in terraform.tfvars)"
  type        = string
}

resource "aws_vpc_security_group_ingress_rule" "ssh_from_my_ip" {
  security_group_id = aws_security_group.WebServerSG.id
  ip_protocol       = "tcp"
  from_port         = 22
  to_port           = 22
  cidr_ipv4         = "${var.my_ip}/32"
  description       = "Allow SSH from my IP only"
}

// DB is in a private subnet: SSH to it by jumping through the web server
resource "aws_vpc_security_group_ingress_rule" "db_ssh_from_web" {
  security_group_id            = aws_security_group.DBServerSG.id
  ip_protocol                  = "tcp"
  from_port                    = 22
  to_port                      = 22
  referenced_security_group_id = aws_security_group.WebServerSG.id
  description                  = "Allow SSH from web servers only"
}

// Terraform removes AWS's default allow-all egress rule, so add it back
resource "aws_vpc_security_group_egress_rule" "web_all_out" {
  security_group_id = aws_security_group.WebServerSG.id
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
  description       = "Allow all outbound traffic"
}

resource "aws_vpc_security_group_egress_rule" "db_all_out" {
  security_group_id = aws_security_group.DBServerSG.id
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
  description       = "Allow all outbound traffic (via NAT)"
}

// okay let's create a key pair to access the instance now
resource "tls_private_key" "vpc_tutorial" {
  algorithm = "RSA"
  rsa_bits  = 4096
}

resource "aws_key_pair" "vpc_tutorial" {
  key_name   = "vpc-tutorial-key"
  public_key = tls_private_key.vpc_tutorial.public_key_openssh
}

resource "local_sensitive_file" "vpc_tutorial_pem" {
  content         = tls_private_key.vpc_tutorial.private_key_pem
  filename        = "${path.module}/vpc-tutorial-key.pem"
  file_permission = 0400
}

data "aws_ami" "amazon_linux_2" {
  most_recent = true
  owners      = ["amazon"]

  filter {
    name   = "name"
    values = ["amzn2-ami-hvm-*-x86_64-gp2"]
  }

  filter {
    name   = "state"
    values = ["available"]
  }
}

resource "aws_instance" "web_server" {
  ami                         = data.aws_ami.amazon_linux_2.id
  instance_type               = "t2.micro"
  key_name                    = aws_key_pair.vpc_tutorial.key_name
  subnet_id                   = aws_subnet.public_subnet_az1.id
  vpc_security_group_ids      = [aws_security_group.WebServerSG.id]
  associate_public_ip_address = true

  user_data = <<-EOF
    #!/bin/bash
    yum update -y
    yum install -y httpd
    systemctl start httpd
    systemctl enable httpd
    echo "<h1>Hello from $(hostname -f)</h1>" > /var/www/html/index.html
  EOF

  tags = {
    Name = "WebServer"
  }
}

resource "aws_instance" "db_server" {
  ami                    = data.aws_ami.amazon_linux_2.id
  count                  = 1
  instance_type          = "t2.micro"
  key_name               = aws_key_pair.vpc_tutorial.key_name
  subnet_id              = aws_subnet.private_subnet_az1.id
  vpc_security_group_ids = [aws_security_group.DBServerSG.id]

  user_data = <<-EOF
    #!/bin/bash
    yum update -y
    yum install -y mariadb-server
    systemctl start mariadb
    systemctl enable mariadb
  EOF

  tags = {
    Name = "DBServer"
  }
}
