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
