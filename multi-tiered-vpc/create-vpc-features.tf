// Highly available, multi-tiered VPC
//
// Builds on ../aws-vpcs, which had two single points of failure: one NAT gateway
// and one public web server. Here every tier except the database spans two
// Availability Zones (AZs).
//
// How a request flows:
//   visitor -> internet gateway -> load balancer (public subnets)
//           -> app servers (private subnets) -> database (private subnet)
//
// How the private servers reach out:
//   S3 traffic      -> S3 gateway endpoint (free)
//   everything else -> the NAT gateway in the same AZ -> internet gateway
//
// Cost warning: the NAT gateways, load balancer and public IPv4 addresses bill by
// the hour even when idle. Run `terraform destroy` when you are done.

terraform {
  required_version = ">=1.5.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

// The AZs and the S3 endpoint below are hard-coded to us-east-1.
// If you change the region, change those too.
provider "aws" {
  region = "us-east-1"
}

// ---------------------------------------------------------------------------
// Network: the VPC and its four subnets
// ---------------------------------------------------------------------------

// The private network everything else lives in (65,536 addresses)
resource "aws_vpc" "my_vpc" {
  cidr_block           = "10.0.0.0/16"
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = {
    Name = "MyVPC"
  }
}

// Public subnets, one per AZ: these hold the load balancer and the NAT gateways.
// No servers run here.
resource "aws_subnet" "public_subnet_az1" {
  vpc_id                  = aws_vpc.my_vpc.id
  cidr_block              = "10.0.0.0/24"
  availability_zone       = "us-east-1a"
  map_public_ip_on_launch = true

  tags = {
    Name = "Public-Subnet-AZ1"
  }
}

resource "aws_subnet" "public_subnet_az2" {
  vpc_id                  = aws_vpc.my_vpc.id
  cidr_block              = "10.0.1.0/24"
  availability_zone       = "us-east-1b"
  map_public_ip_on_launch = true

  tags = {
    Name = "Public-Subnet-AZ2"
  }
}

// Private subnets, one per AZ: these hold the app servers and the database.
// Nothing here gets a public IP.
resource "aws_subnet" "private_subnet_az1" {
  vpc_id            = aws_vpc.my_vpc.id
  cidr_block        = "10.0.2.0/24"
  availability_zone = "us-east-1a"

  tags = {
    Name = "Private-Subnet-AZ1"
  }
}

resource "aws_subnet" "private_subnet_az2" {
  vpc_id            = aws_vpc.my_vpc.id
  cidr_block        = "10.0.3.0/24"
  availability_zone = "us-east-1b"

  tags = {
    Name = "Private-Subnet-AZ2"
  }
}

// ---------------------------------------------------------------------------
// Public routing: internet gateway
// ---------------------------------------------------------------------------

// The VPC's door to the internet, in both directions. AWS runs it redundantly
// across AZs, so one is enough.
resource "aws_internet_gateway" "MyIGW" {
  vpc_id = aws_vpc.my_vpc.id

  tags = {
    Name = "MyIGW"
  }
}

// Both public subnets can share a route table because they share the internet gateway
resource "aws_route_table" "Public-RT" {
  vpc_id = aws_vpc.my_vpc.id

  tags = {
    Name = "Public-RT"
  }
}

// This route is what makes the subnets "public": anything not addressed to the
// VPC itself goes to the internet gateway
resource "aws_route" "public_internet_access" {
  route_table_id         = aws_route_table.Public-RT.id
  destination_cidr_block = "0.0.0.0/0"
  gateway_id             = aws_internet_gateway.MyIGW.id
}

// Attach the route table to each public subnet
resource "aws_route_table_association" "public_route_table_az1" {
  subnet_id      = aws_subnet.public_subnet_az1.id
  route_table_id = aws_route_table.Public-RT.id
}

resource "aws_route_table_association" "public_route_table_az2" {
  subnet_id      = aws_subnet.public_subnet_az2.id
  route_table_id = aws_route_table.Public-RT.id
}

// ---------------------------------------------------------------------------
// Private routing: one NAT gateway per AZ
//
// A NAT gateway lets private servers start connections to the internet without
// letting the internet start connections to them. Each one lives in a single AZ,
// so each AZ gets its own: if us-east-1a fails, us-east-1b still has a way out.
// ---------------------------------------------------------------------------

// Each NAT gateway needs a fixed public IP (an Elastic IP)
resource "aws_eip" "nat_eip_az1" {
  domain = "vpc"

  tags = {
    Name = "NAT-Gateway-EIP-AZ1"
  }
}

resource "aws_eip" "nat_eip_az2" {
  domain = "vpc"

  tags = {
    Name = "NAT-Gateway-EIP-AZ2"
  }
}

// NAT gateways sit in the public subnets because they need the internet gateway.
// Terraform can't infer that dependency from the references, hence depends_on.
resource "aws_nat_gateway" "nat_gateway_az1" {
  subnet_id     = aws_subnet.public_subnet_az1.id
  allocation_id = aws_eip.nat_eip_az1.id

  tags = {
    Name = "NAT-Gateway-AZ1"
  }

  depends_on = [aws_internet_gateway.MyIGW]
}

resource "aws_nat_gateway" "nat_gateway_az2" {
  subnet_id     = aws_subnet.public_subnet_az2.id
  allocation_id = aws_eip.nat_eip_az2.id

  tags = {
    Name = "NAT-Gateway-AZ2"
  }

  depends_on = [aws_internet_gateway.MyIGW]
}

// A route table can hold only one 0.0.0.0/0 route, so sending each AZ to its own
// NAT gateway takes one private route table per AZ
resource "aws_route_table" "Private-RT-AZ1" {
  vpc_id = aws_vpc.my_vpc.id

  tags = {
    Name = "Private-RT-AZ1"
  }
}

resource "aws_route_table" "Private-RT-AZ2" {
  vpc_id = aws_vpc.my_vpc.id

  tags = {
    Name = "Private-RT-AZ2"
  }
}

// Send each AZ's outbound traffic to the NAT gateway in that same AZ
resource "aws_route" "private_nat_access_az1" {
  route_table_id         = aws_route_table.Private-RT-AZ1.id
  destination_cidr_block = "0.0.0.0/0"
  nat_gateway_id         = aws_nat_gateway.nat_gateway_az1.id
}

resource "aws_route" "private_nat_access_az2" {
  route_table_id         = aws_route_table.Private-RT-AZ2.id
  destination_cidr_block = "0.0.0.0/0"
  nat_gateway_id         = aws_nat_gateway.nat_gateway_az2.id
}

// Attach each private route table to its subnet
resource "aws_route_table_association" "private_route_table_az1" {
  subnet_id      = aws_subnet.private_subnet_az1.id
  route_table_id = aws_route_table.Private-RT-AZ1.id
}

resource "aws_route_table_association" "private_route_table_az2" {
  subnet_id      = aws_subnet.private_subnet_az2.id
  route_table_id = aws_route_table.Private-RT-AZ2.id
}

// ---------------------------------------------------------------------------
// S3 gateway endpoint
//
// AWS adds a route for S3's addresses to the route tables listed here. It is more
// specific than 0.0.0.0/0, so S3 traffic takes the endpoint and skips the NAT
// gateway's per-GB charge. Gateway endpoints are free.
// ---------------------------------------------------------------------------

resource "aws_vpc_endpoint" "s3" {
  vpc_id            = aws_vpc.my_vpc.id
  service_name      = "com.amazonaws.us-east-1.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids = [
    aws_route_table.Private-RT-AZ1.id,
    aws_route_table.Private-RT-AZ2.id,
  ]

  tags = {
    Name = "S3-Gateway-Endpoint"
  }
}

// ---------------------------------------------------------------------------
// Chained security groups: internet -> ALB-SG -> AppServerSG -> DBServerSG
//
// Each tier accepts traffic only from the tier in front of it. The rules name a
// security group instead of an IP range, so they keep working as Auto Scaling
// adds and removes servers.
// ---------------------------------------------------------------------------

resource "aws_security_group" "ALB-SG" {
  name        = "ALB-SG"
  description = "Security Group for the load balancer"
  vpc_id      = aws_vpc.my_vpc.id

  tags = {
    Name = "ALB-SG"
  }
}

resource "aws_security_group" "AppServerSG" {
  name        = "AppServerSG"
  description = "Security Group for app servers"
  vpc_id      = aws_vpc.my_vpc.id

  tags = {
    Name = "AppServerSG"
  }
}

resource "aws_security_group" "DBServerSG" {
  name        = "DBServerSG"
  description = "Security Group for Database servers"
  vpc_id      = aws_vpc.my_vpc.id

  tags = {
    Name = "DBServerSG"
  }
}

// Link 1: the load balancer is the only thing open to the internet
resource "aws_vpc_security_group_ingress_rule" "alb_http_80" {
  security_group_id = aws_security_group.ALB-SG.id
  ip_protocol       = "tcp"
  from_port         = 80
  to_port           = 80
  cidr_ipv4         = "0.0.0.0/0"
  description       = "Allow HTTP traffic from anywhere"
}

// Link 2: app servers accept HTTP only from the load balancer
resource "aws_vpc_security_group_ingress_rule" "app_http_from_alb" {
  security_group_id            = aws_security_group.AppServerSG.id
  ip_protocol                  = "tcp"
  from_port                    = 80
  to_port                      = 80
  referenced_security_group_id = aws_security_group.ALB-SG.id
  description                  = "Allow HTTP from the load balancer only"
}

// Link 3: the database accepts MySQL only from app servers
resource "aws_vpc_security_group_ingress_rule" "mysql_from_app_sg" {
  security_group_id            = aws_security_group.DBServerSG.id
  ip_protocol                  = "tcp"
  from_port                    = 3306
  to_port                      = 3306
  referenced_security_group_id = aws_security_group.AppServerSG.id
  description                  = "Allow MySQL from app servers only"
}

// Outbound rules. AWS normally allows all outbound traffic, but Terraform removes
// that default rule, so each tier has to be given what it needs.

// The load balancer only ever talks to the app servers (requests and health checks)
resource "aws_vpc_security_group_egress_rule" "alb_to_app" {
  security_group_id            = aws_security_group.ALB-SG.id
  ip_protocol                  = "tcp"
  from_port                    = 80
  to_port                      = 80
  referenced_security_group_id = aws_security_group.AppServerSG.id
  description                  = "Allow HTTP to app servers only"
}

// App and database servers download packages at boot. "-1" means every protocol.
resource "aws_vpc_security_group_egress_rule" "app_all_out" {
  security_group_id = aws_security_group.AppServerSG.id
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
  description       = "Allow all outbound traffic (via NAT)"
}

resource "aws_vpc_security_group_egress_rule" "db_all_out" {
  security_group_id = aws_security_group.DBServerSG.id
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
  description       = "Allow all outbound traffic (via NAT)"
}

// ---------------------------------------------------------------------------
// Application Load Balancer (ALB)
//
// Three parts: the load balancer itself, a target group (the list of servers it
// can send to), and a listener (which port to accept, and where to forward it).
// ---------------------------------------------------------------------------

// Placed in both public subnets, so it keeps serving if one AZ fails
resource "aws_lb" "app" {
  name               = "app-alb"
  load_balancer_type = "application"
  security_groups    = [aws_security_group.ALB-SG.id]
  subnets            = [aws_subnet.public_subnet_az1.id, aws_subnet.public_subnet_az2.id]

  // An internet-facing ALB can't be created until the VPC has an internet gateway
  depends_on = [aws_internet_gateway.MyIGW]
}

// The Auto Scaling group adds and removes servers here automatically.
// The ALB requests /health.php from each one and only sends visitors to those that
// answer. That page deliberately doesn't use the database: if it did, a database
// outage would make Auto Scaling replace every healthy app server, over and over.
resource "aws_lb_target_group" "app" {
  name     = "app-servers"
  port     = 80
  protocol = "HTTP"
  vpc_id   = aws_vpc.my_vpc.id

  health_check {
    path = "/health.php"
  }
}

// Accept HTTP on port 80 and forward it to the app servers
resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.app.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.app.arn
  }
}

// ---------------------------------------------------------------------------
// App servers: launch template and Auto Scaling group
// ---------------------------------------------------------------------------

// Look up the newest Amazon Linux 2023 image instead of hard-coding an AMI ID.
// ../aws-vpcs used Amazon Linux 2, which AWS stopped supporting on 2026-06-30.
data "aws_ami" "amazon_linux_2023" {
  most_recent = true
  owners      = ["amazon"]

  filter {
    name   = "name"
    values = ["al2023-ami-2023.*-x86_64"]
  }

  filter {
    name   = "state"
    values = ["available"]
  }
}

// The recipe the Auto Scaling group follows for every server it launches
resource "aws_launch_template" "app" {
  name_prefix            = "app-server-"
  image_id               = data.aws_ami.amazon_linux_2023.id
  instance_type          = "t2.micro"
  vpc_security_group_ids = [aws_security_group.AppServerSG.id]

  // Require IMDSv2: the instance metadata service only answers requests with a token
  metadata_options {
    http_tokens = "required"
  }

  // Runs once at first boot:
  //   1. Install Apache and PHP.
  //   2. Ask the metadata service which AZ this server is in.
  //   3. Give PHP its settings as environment variables. They stay out of the web
  //      root, so Apache can never serve the password as a file.
  //   4. Write the demo page. Each request saves a visit to MariaDB, then shows the
  //      totals per AZ. Both servers show the same numbers because they share the
  //      database.
  // Launch templates need user data base64 encoded.
  user_data = base64encode(<<-EOF
    #!/bin/bash
    dnf upgrade -y
    dnf install -y httpd php-fpm php-mysqlnd

    TOKEN=$(curl -s -X PUT -H "X-aws-ec2-metadata-token-ttl-seconds: 60" http://169.254.169.254/latest/api/token)
    AZ=$(curl -s -H "X-aws-ec2-metadata-token: $TOKEN" http://169.254.169.254/latest/meta-data/placement/availability-zone)

    install -m 600 /dev/null /etc/php-fpm.d/zz-app.conf
    cat > /etc/php-fpm.d/zz-app.conf <<CONF
    [www]
    env[AZ] = $AZ
    env[DB_HOST] = ${aws_instance.db_server.private_ip}
    env[DB_PASSWORD] = ${random_password.db_app.result}
    CONF

    echo '<?php echo "ok";' > /var/www/html/health.php

    cat > /var/www/html/index.php <<'PHP'
    <?php
    $rows = [];
    $error = false;
    try {
        $db = new PDO(
            'mysql:host=' . getenv('DB_HOST') . ';dbname=demo;charset=utf8mb4',
            'app',
            getenv('DB_PASSWORD'),
            [PDO::ATTR_TIMEOUT => 3]
        );
        $db->prepare('INSERT INTO visits (az) VALUES (?)')->execute([getenv('AZ')]);
        $rows = $db->query('SELECT az, COUNT(*) AS total FROM visits GROUP BY az ORDER BY az')->fetchAll();
    } catch (PDOException $e) {
        error_log($e->getMessage());
        http_response_code(503);
        $error = true;
    }
    ?>
    <!DOCTYPE html>
    <html lang="en">
    <head><meta charset="utf-8"><title>Multi-tiered VPC demo</title></head>
    <body>
    <h1>Hello from <?= htmlspecialchars(gethostname()) ?> in <?= htmlspecialchars(getenv('AZ')) ?></h1>
    <?php if ($error): ?>
    <p>The database is not available.</p>
    <?php else: ?>
    <h2>Visits stored in the database</h2>
    <ul>
    <?php foreach ($rows as $row): ?>
    <li><?= htmlspecialchars($row['az']) ?>: <?= $row['total'] ?></li>
    <?php endforeach ?>
    </ul>
    <?php endif ?>
    </body>
    </html>
    PHP

    systemctl enable php-fpm httpd
    systemctl start php-fpm httpd
  EOF
  )
}

// Keeps at least 2 servers running, balanced across the two private subnets, and
// replaces any that fail. It starts at 2 and may go up to 4, but nothing raises the
// count on its own: that would take a scaling policy.
resource "aws_autoscaling_group" "app" {
  name                = "app-asg"
  min_size            = 2
  max_size            = 4
  vpc_zone_identifier = [aws_subnet.private_subnet_az1.id, aws_subnet.private_subnet_az2.id]
  target_group_arns   = [aws_lb_target_group.app.arn]

  // "ELB" also replaces servers that are running but fail the ALB health check, such
  // as when Apache has crashed. The default, "EC2", only notices a failed instance.
  // The grace period gives a new server 5 minutes to install before checks count.
  health_check_type         = "ELB"
  health_check_grace_period = 300

  launch_template {
    id      = aws_launch_template.app.id
    version = aws_launch_template.app.latest_version
  }

  tag {
    key                 = "Name"
    value               = "AppServer"
    propagate_at_launch = true
  }

  // User data downloads packages at boot and is not retried, so the way out to the
  // internet has to exist before the first server starts
  depends_on = [
    aws_route.private_nat_access_az1,
    aws_route.private_nat_access_az2,
    aws_route_table_association.private_route_table_az1,
    aws_route_table_association.private_route_table_az2,
    aws_vpc_endpoint.s3,
    aws_vpc_security_group_egress_rule.app_all_out,
  ]
}

// ---------------------------------------------------------------------------
// Database
// ---------------------------------------------------------------------------

// The password the app servers use to log in to MariaDB. Letters and numbers only,
// so it needs no escaping in the scripts.
// shortcut: it is stored in plain text in terraform.tfstate and user data, use Secrets Manager for real data
resource "random_password" "db_app" {
  length  = 32
  special = false
}

// MariaDB on a single server in us-east-1a, reachable only from the app servers.
// At first boot it creates the demo database, its table, and an "app" user that can
// only log in from inside the VPC and only read and add rows.
// shortcut: one database in one AZ is still a single point of failure, use RDS Multi-AZ for real data
resource "aws_instance" "db_server" {
  ami                    = data.aws_ami.amazon_linux_2023.id
  instance_type          = "t2.micro"
  subnet_id              = aws_subnet.private_subnet_az1.id
  vpc_security_group_ids = [aws_security_group.DBServerSG.id]

  user_data = <<-EOF
    #!/bin/bash
    dnf upgrade -y
    dnf install -y mariadb105-server
    systemctl start mariadb
    systemctl enable mariadb

    mysql <<'SQL'
    CREATE DATABASE demo;
    CREATE TABLE demo.visits (
      id INT AUTO_INCREMENT PRIMARY KEY,
      az VARCHAR(20) NOT NULL,
      visited_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
    );
    CREATE USER 'app'@'10.0.%' IDENTIFIED BY '${random_password.db_app.result}';
    GRANT SELECT, INSERT ON demo.* TO 'app'@'10.0.%';
    SQL
  EOF

  tags = {
    Name = "DBServer"
  }

  // Same reason as the Auto Scaling group: outbound access has to exist before boot
  depends_on = [
    aws_route.private_nat_access_az1,
    aws_route_table_association.private_route_table_az1,
    aws_vpc_endpoint.s3,
    aws_vpc_security_group_egress_rule.db_all_out,
  ]
}

// ---------------------------------------------------------------------------
// Outputs
// ---------------------------------------------------------------------------

// Printed after apply. Refresh the page a few times to see both AZs answer.
output "alb_dns_name" {
  description = "Open http://<this address> to reach the app"
  value       = aws_lb.app.dns_name
}
